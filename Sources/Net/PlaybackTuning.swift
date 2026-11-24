import Foundation

/// 播放侧还需要的两个小常量。
///
/// 以前这两个挂在片源站那个类上，片源站整个下线之后搬到这里——
/// 播放器不该为了一个 UA 或一个时长阈值，去碰一个已经不存在的源。
enum PlaybackTuning {

    /// 一条探好的播放地址，多久之后算「可能已经过期」。
    ///
    /// 各家给的地址基本都带签名，30 分钟是实测比较稳的一档：
    /// 放更久还接着用，十次里有两三次打开是 403 或者空流；压得更短，
    /// 看长片时会自己跟自己的续期撞上，画面被无缘无故打断。
    static let maxListAge: TimeInterval = 30 * 60

    /// mpv 的 `http-header-fields` 是用逗号切分多个头的，
    /// UA 里带逗号（就是 `(KHTML, like Gecko)` 那个）会把头切坏，
    /// 所以这里这个 UA 特意把逗号去掉了。
    static let noCommaUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 16_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML like Gecko) Version/16.5 Mobile/15E148 Safari/604.1"
}
