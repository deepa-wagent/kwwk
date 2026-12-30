import Foundation
import Testing
@testable import KWWKAI

/// `ProviderFailure.outcome` is what host applications (backends, desktop
/// and mobile clients) show and act on. The provider quirks behind it live here, once; the
/// recorded refusals under Fixtures/ProviderErrors pin the rest.
@Suite("Provider failure outcome")
struct ProviderFailureOutcomeTests {
    @Test("provider quirks land on the outcome they mean", arguments: [
        // Kimi refuses an over-plan context as 401.
        (ProviderFailure(message: #"{"error":{"type":"authentication_error","message":"Your current plan supports only k3 up to 256K context. 1M context is available on higher-tier Kimi Code plans."},"type":"error"}"#, httpStatus: 401), ProviderFailure.Outcome.contextTooLong),
        // Kimi reports a spent plan window as 403.
        (ProviderFailure(message: "You've reached your 5-hour usage limit. Your quota will reset when the current 5-hour window ends. To continue now, purchase extra usage or upgrade your plan: https://www.kimi.com/membership/subscription?tab=quota", httpStatus: 403), .quotaExhausted),
        // Cursor's region refusal is not about the login.
        (ProviderFailure(message: "This region is not yet available for your team", providerCode: "unauthenticated"), .requestRejected),
        // A 403 naming the plan is the account's limit, not a dead login.
        (ProviderFailure(message: "Your plan does not include this model", httpStatus: 403), .accessDenied),
        // A gRPC `unauthenticated` with no status is a refused login.
        (ProviderFailure(message: "Authentication error: If you are logged in, try logging out and back in.", providerCode: "unauthenticated"), .signInRequired),
        (ProviderFailure(message: "overloaded", httpStatus: 529), .serviceUnavailable),
        (ProviderFailure(message: "slow down", httpStatus: 429), .rateLimited),
    ])
    func quirks(failure: ProviderFailure, outcome: ProviderFailure.Outcome) {
        #expect(failure.outcome == outcome, "\(failure)")
    }

    /// Host-neutral rules for what a user is told:
    /// prose names no cause, the outer 5xx governs, and transport evidence
    /// alone says only network, timeout or cancelled.
    @Test("prose alone names no cause", arguments: [
        "HTTP 402 insufficient_quota", "model not found", "quota exceeded", "authentication_error",
        "Error Domain=NSURLErrorDomain Code=-1001", "connection failed", "usage_limit_reached",
    ])
    func proseIsUnknown(text: String) {
        #expect(ProviderFailure(message: text).outcome == .unknown)
    }

    @Test("a 5xx governs whatever code rides along")
    func serverStatusGoverns() {
        #expect(ProviderFailure(message: "x", httpStatus: 503, providerCode: "insufficient_quota").outcome == .serviceUnavailable)
        #expect(ProviderFailure(message: "x", httpStatus: 504).outcome == .timeout)
    }

    @Test("transport evidence alone says only network, timeout or cancelled")
    func transportOnly() {
        #expect(ProviderFailure(message: "x", transportDomain: NSURLErrorDomain, transportCode: -1001).outcome == .timeout)
        #expect(ProviderFailure(message: "x", transportDomain: NSURLErrorDomain, transportCode: -1005).outcome == .network)
        #expect(ProviderFailure(message: "x", transportDomain: NSURLErrorDomain, transportCode: -999).outcome == .cancelled)
        #expect(ProviderFailure(message: "x", transportDomain: NSPOSIXErrorDomain, transportCode: Int.max).outcome == .unknown)
    }

    @Test("capture unwraps OAuthCredentialSourceError, classifies OAuthRefreshError, and parses HTTPClientError JSON")
    func captureOAuthAndHTTPClientErrors() {
        let rejected = OAuthRefreshError(
            providerId: "anthropic",
            kind: .rejected,
            status: 400,
            detail: #"{"error":"invalid_grant"}"#
        )
        let wrappedRejected = OAuthCredentialSourceError(providerId: "anthropic", underlying: rejected)
        let capturedRejected = ProviderFailure.capture(wrappedRejected)
        #expect(capturedRejected.category == .authentication)
        #expect(capturedRejected.isCredentialRejection == true)
        #expect(capturedRejected.outcome == .signInRequired)
        #expect(capturedRejected.isRetryable == false)

        // 403 on refresh endpoint is `.unavailable` (e.g. bot check), not a credential rejection.
        let unavailable = OAuthRefreshError(
            providerId: "openai-codex",
            kind: .unavailable,
            status: 403,
            detail: "cloudflare challenge"
        )
        let capturedUnavailable = ProviderFailure.capture(
            OAuthCredentialSourceError(providerId: "openai-codex", underlying: unavailable)
        )
        #expect(capturedUnavailable.category == .server)
        #expect(capturedUnavailable.outcome == .serviceUnavailable)
        #expect(capturedUnavailable.isRetryable == true)

        // HTTPClientError.unexpectedStatus parses structured JSON payloads.
        let httpError = HTTPClientError.unexpectedStatus(
            429,
            body: #"{"error":{"type":"usage_limit_reached","message":"Plan limit reached","resets_at":1800000000}}"#
        )
        let capturedHTTP = ProviderFailure.capture(httpError)
        #expect(capturedHTTP.httpStatus == 429)
        #expect(capturedHTTP.providerCode == "usage_limit_reached")
        #expect(capturedHTTP.message == "Plan limit reached")
        #expect(capturedHTTP.resetsAt == 1_800_000_000)
        #expect(capturedHTTP.category == .quota)
        #expect(capturedHTTP.outcome == .quotaExhausted)

        // Anthropic 401 long-context extra-usage refusal is accessDenied, NOT signInRequired.
        let longContext401 = ProviderFailure(
            message: "Extra usage is required for long context requests.",
            httpStatus: 401,
            providerCode: "authentication_error"
        )
        #expect(longContext401.category == .authentication)
        #expect(longContext401.isCredentialRejection == false)
        #expect(longContext401.outcome == .accessDenied)
    }

    @Test("payload extracts Vapor abort reason field into failure message")
    func payloadExtractsVaporAbortReason() {
        let vaporAbort = HTTPClientError.unexpectedStatus(
            402,
            body: #"{"error":true,"code":"airbuild_llm_quota_exceeded","reason":"Monthly LLM quota exceeded"}"#
        )
        let captured = ProviderFailure.capture(vaporAbort)
        #expect(captured.httpStatus == 402)
        #expect(captured.providerCode == "airbuild_llm_quota_exceeded")
        #expect(captured.message == "Monthly LLM quota exceeded")
        #expect(captured.category == .quota)
        #expect(captured.outcome == .quotaExhausted)

        let nestedReason = ProviderFailure.payload(
            .object([
                "error": .object([
                    "code": .string("quota_limit"),
                    "reason": .string("Nested reason detail"),
                ]),
            ]),
            fallback: "fallback"
        )
        #expect(nestedReason.providerCode == "quota_limit")
        #expect(nestedReason.message == "Nested reason detail")
    }
}
