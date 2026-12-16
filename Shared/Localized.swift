import Foundation

/// Keep wire and state identifiers stable when the devices use different languages.
func localized(_ key: String) -> String {
    for prefix in ["오디오 준비 실패 · ", "AirPods 입력을 열 수 없습니다 · "] where key.hasPrefix(prefix) {
        return NSLocalizedString(prefix,comment:"") + key.dropFirst(prefix.count)
    }
    return NSLocalizedString(key,comment:"")
}
