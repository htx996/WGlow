import Foundation
import Network

public extension Error {
    var wglowMessage: String {
        if let network = self as? NWError {
            switch network {
            case .posix(.ECONNREFUSED): return "设备拒绝连接，请检查地址和端口。"
            case .posix(.ETIMEDOUT): return "设备响应超时，请检查设备电源和网络。"
            case .posix(.ENETDOWN), .posix(.ENETUNREACH), .posix(.EHOSTUNREACH):
                return "设备不可达，请检查局域网连接。"
            case .posix(.ECONNRESET), .posix(.EPIPE): return "设备连接已中断，请检查网络。"
            case .dns: return "无法解析设备地址，请检查主机名或 IP 地址。"
            default: break
            }
        }
        let issue = self as NSError
        if issue.domain == NSURLErrorDomain {
            switch issue.code {
            case NSURLErrorNotConnectedToInternet: return "网络未连接，请检查 Mac 的网络连接。"
            case NSURLErrorTimedOut: return "设备响应超时，请检查设备电源和网络。"
            case NSURLErrorNetworkConnectionLost: return "设备连接已中断，请检查网络。"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "找不到设备，请检查主机名或 IP 地址。"
            case NSURLErrorCannotConnectToHost: return "无法连接设备，请检查地址、端口和局域网连接。"
            case NSURLErrorBadURL, NSURLErrorUnsupportedURL: return "设备地址无效，请检查主机名和端口。"
            case NSURLErrorCancelled: return "请求已取消。"
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted: return "无法建立安全连接，请检查设备的 HTTPS 设置和证书。"
            default: break
            }
        }
        if self is CancellationError { return "操作已取消。" }
        if self is DecodingError { return "数据格式不正确，请检查文件或设备响应。" }
        if let message = (self as? LocalizedError)?.errorDescription, !message.isEmpty { return message }
        if issue.domain == NSCocoaErrorDomain {
            switch issue.code {
            case NSFileReadNoSuchFileError, NSFileNoSuchFileError: return "文件不存在，请重新选择。"
            case NSFileWriteOutOfSpaceError: return "磁盘空间不足，无法写入文件。"
            case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return "无权访问文件，请检查文件权限。"
            default: break
            }
        }
        // Retain system diagnostic details for errors without a known translation.
        return issue.localizedDescription
    }
}
