import Foundation

/// 本地原生引擎相关的派生值与安全书签处理。沙盒 app 要跨启动读用户选的模型目录，
/// 必须存 security-scoped 书签、用时 start/stopAccessingSecurityScopedResource。
extension ASRConfig {

    /// 强制转写语言：空 → nil（让模型自动检测）。
    var forcedTranscribeLanguage: String? {
        let l = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return l.isEmpty ? nil : l
    }

    /// 对齐分词语言。zh/en/混合都落到 speech-swift 的默认分词（CJK 逐字 + 其它按空白），
    /// 与 `SentenceGrouper` 一致；空时用 "English"（同样走默认分词，对中文无副作用）。
    /// 日/韩若在这里传对应语言会改用 NL 分词，与 grouper 的逐字计数不一致（近似，同远程服务）。
    var alignLanguage: String {
        forcedTranscribeLanguage ?? "English"
    }

    /// 句子级切分的单句最大字符数；0 → nil（不限长）。
    var maxSentenceChars: Int? {
        localMaxSentenceChars > 0 ? localMaxSentenceChars : nil
    }

    /// 本地引擎是否已配置好两个模型目录（供 UI 判断能否开始）。
    var localModelsConfigured: Bool {
        localASRModelBookmark != nil && localAlignerModelBookmark != nil
    }

    // MARK: - 安全书签

    /// 用户选好模型文件夹后调用：生成书签 + 记录显示路径。isAligner 区分 ASR / 对齐模型。
    func setLocalModelDirectory(_ url: URL, isAligner: Bool) {
        let bookmark = try? url.bookmarkData(options: .withSecurityScope,
                                             includingResourceValuesForKeys: nil, relativeTo: nil)
        if isAligner {
            localAlignerModelBookmark = bookmark
            localAlignerModelPath = url.path(percentEncoded: false)
        } else {
            localASRModelBookmark = bookmark
            localASRModelPath = url.path(percentEncoded: false)
        }
    }

    /// 解析书签为 URL（不含 start-access）。书签失效返回 nil。
    private func resolveBookmark(_ data: Data?) -> URL? {
        guard let data else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        return url
    }

    /// 解析两个模型目录 URL；任一未设置/失效则抛错。调用方需自行 start/stopAccessingSecurityScopedResource。
    func localModelURLs() throws -> (asr: URL, aligner: URL) {
        guard let asr = resolveBookmark(localASRModelBookmark) else {
            throw LocalASREngine.LocalASRError.emptyModelDirectory
        }
        guard let aligner = resolveBookmark(localAlignerModelBookmark) else {
            throw LocalASREngine.LocalASRError.emptyModelDirectory
        }
        return (asr, aligner)
    }
}
