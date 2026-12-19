import Foundation

/// Turns a network or decoding error into what the user can check, instead of the system's
/// "The data couldn't be read because it isn't in the correct format." Anything it does not
/// know keeps its own text.
public enum FondationErrorText {
    public static func describe(_ error: Error) -> String {
        if let url = error as? URLError { return describe(url) }
        if error is DecodingError {
            return "Your Mac sent an answer this app can't read. Update Fondation on both devices."
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return describe(URLError(URLError.Code(rawValue: ns.code))) }
        return error.localizedDescription
    }

    static func describe(_ error: URLError) -> String {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            return "This device is offline. Check Wi-Fi or mobile data."
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .timedOut:
            return "Your Mac isn't answering. Check that it's awake and that Fondation is open."
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
             .userAuthenticationRequired, .userCancelledAuthentication:
            return "The secure link to your Mac failed. Pair this device again in Settings."
        case .badServerResponse, .cannotParseResponse, .cannotDecodeContentData, .cannotDecodeRawData:
            return "Your Mac sent an answer this app can't read. Try again, or update Fondation on both devices."
        default:
            return error.localizedDescription
        }
    }
}
