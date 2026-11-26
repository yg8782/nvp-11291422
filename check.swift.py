#!/usr/bin/env python3
"""夜匣客户端静态检查（本机无 iOS SDK 时的最低防线）。

做三件事：
1. 用 tree-sitter-swift 解析每个 .swift，报出所有 ERROR / 缺节点（语法层）。
2. 语义层里最容易漏、而且在云端才炸的一类：**扩展（extension）里写了存储属性**。
   Swift 只允许扩展放计算属性和 static 属性，实例存储属性必须写在类型体里。
   v268 就是这个错，编译直接红 5 条。
3. **调了不存在的单例**：`SomeType.shared.xxx`，可 SomeType 根本没声明 `static let shared`。
   v306 就是这个错（`AppStore.shared.items`，AppStore 是 @StateObject、没单例），
   语法检查一路绿灯，到云端才报 `type 'AppStore' has no member 'shared'`。

用法：python3 check.swift.py [源码根目录]
"""
import re
import sys, glob, os
from tree_sitter import Language, Parser
import tree_sitter_swift

LANG = Language(tree_sitter_swift.language())
parser = Parser(LANG)

STATIC_WORDS = {"static", "class"}
TYPE_NODES = {"class_declaration", "struct_declaration", "enum_declaration", "protocol_declaration"}
SHARED_DECL = re.compile(r"\b(?:static|class)\s+(?:let|var)\s+shared\b")
SHARED_REF = re.compile(r"\b([A-Z][A-Za-z0-9_]*)\.shared\b")
TYPE_HEAD = re.compile(r"\b(?:class|struct|enum|protocol|extension)\s+([A-Za-z_][\w.]*)")


def decode(n, src):
    return src[n.start_byte:n.end_byte].decode("utf-8", "replace")


def is_static(node, src):
    for ch in node.children:
        if ch.type == "modifiers":
            words = decode(ch, src).split()
            if any(w in STATIC_WORDS for w in words):
                return True
    return False


def is_computed(node):
    return any(ch.type == "computed_property" for ch in node.children)


def is_extension(node, src):
    return any(ch.type == "extension" for ch in node.children)


def check_shared(files):
    """项目里声明的类型，被谁写成 `Type.shared`，可这个类型根本没声明 static shared。

    只查「项目自己声明的类型」，Foundation / SwiftUI 那些不管。
    """
    declared, have_shared = set(), set()
    for f in files:
        src = open(f, "rb").read()
        tree = parser.parse(src)
        stack = [tree.root_node]
        while stack:
            n = stack.pop()
            if n.type in TYPE_NODES:
                head = decode(n, src).split("{")[0]
                m = TYPE_HEAD.search(head)
                body = next((c for c in n.children
                             if c.type in ("class_body", "enum_class_body", "protocol_body")), None)
                if m and body is not None:
                    name = m.group(1).split(".")[0]
                    declared.add(name)
                    if SHARED_DECL.search(decode(body, src)):
                        have_shared.add(name)
            stack.extend(n.children)

    bad = []
    for f in files:
        raw = open(f, "rb").read().decode("utf-8", "replace")
        # 注释里提到 `AppStore.shared` 是在解释历史，不该算错，先把注释剔掉
        text = re.sub(r"/\*.*?\*/", "", raw, flags=re.S)
        for i, line in enumerate(text.split("\n"), 1):
            code = line.split("//")[0]
            for m in SHARED_REF.finditer(code):
                t = m.group(1)
                if t in declared and t not in have_shared:
                    bad.append(f"{f}:{i}: {t} 没声明 static shared → {line.strip()[:100]}")
    return bad


def main(root):
    files = sorted(glob.glob(os.path.join(root, "**", "*.swift"), recursive=True))
    syntax_bad, ext_stored = [], []
    for f in files:
        src = open(f, "rb").read()
        tree = parser.parse(src)
        stack = [tree.root_node]
        while stack:
            n = stack.pop()
            if n.type == "ERROR" or n.is_missing:
                line = src[:n.start_byte].count(b"\n") + 1
                snippet = decode(n, src)[:80].replace("\n", " ")
                syntax_bad.append(f"{f}:{line}: 语法节点 {n.type} → {snippet}")
            if n.type == "class_declaration" and is_extension(n, src):
                body = next((c for c in n.children if c.type == "class_body"), None)
                if body:
                    for member in body.children:
                        if member.type != "property_declaration":
                            continue
                        if is_static(member, src) or is_computed(member):
                            continue
                        line = src[:member.start_byte].count(b"\n") + 1
                        decl = decode(member, src).split("\n")[0].strip()
                        ext_stored.append(f"{f}:{line}: 扩展里不能放存储属性 → {decl}")
            stack.extend(n.children)

    shared_bad = check_shared(files)

    for m in syntax_bad + ext_stored + shared_bad:
        print(m)
    print(f"\n{len(files)} 个文件 · 语法问题 {len(syntax_bad)} 处 · "
          f"扩展存储属性 {len(ext_stored)} 处 · 缺 shared {len(shared_bad)} 处")
    return 1 if (syntax_bad or ext_stored or shared_bad) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "."))
