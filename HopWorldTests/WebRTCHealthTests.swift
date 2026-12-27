import Foundation
import JavaScriptCore
import XCTest

final class WebRTCHealthTests: XCTestCase {
    func testOnlyAcceptsTheOneLocalDocument() {
        func valid(_ request: String, host: String = "127.0.0.1:12345", extra: String = "") -> Bool {
            let text = "\(request) HTTP/1.1\r\nHost: \(host)\r\n\(extra)\r\n"
            return WebRTCHealthPage.accepts(Data(text.utf8), token: "probe", port: 12345)
        }
        XCTAssertTrue(valid("GET /probe"))
        XCTAssertFalse(valid("GET /other"))
        XCTAssertFalse(valid("GET /probe", host: "other.invalid:12345"))
        XCTAssertFalse(valid("GET /probe", extra: "Host: other.invalid\r\n"))
        XCTAssertFalse(valid("POST /probe"))
    }

    func testDocumentIsPrivateAndContainsOnlyLiteralReferences() {
        let response = WebRTCHealthPage.response(reference: ["1.2.3.4", "2001:db8::1", "node.invalid", "</script><script>"])
        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.contains("Cache-Control: no-store"))
        XCTAssertTrue(text.contains("Referrer-Policy: no-referrer"))
        XCTAssertTrue(text.contains("frame-ancestors 'none'"))
        XCTAssertTrue(text.contains("const reference = [\"1.2.3.4\",\"2001:db8::1\"]"))
        XCTAssertFalse(text.contains("node.invalid"))
        XCTAssertFalse(text.contains("</script><script>"))
        XCTAssertFalse(text.contains("getUserMedia"))
    }

    private func javascript() throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "JavaScript exception") }
        context.evaluateScript(WebRTCHealthPage.assessment)
        return context
    }

    func testMatchingAddressesRequireIndependentReferenceAndCompleteICE() throws {
        let js = try javascript()
        js.evaluateScript("const v4=['1.2.3.4'], v6=['2606:4700:4700::1111'];")
        func result(_ args: String) -> String? {
            js.evaluateScript("assess(\(args)).state")?.toString()
        }
        XCTAssertEqual(result("v4,v4,v4,true"), "match")
        XCTAssertEqual(result("v6,v6,['2606:4700:4700:0:0:0:0:1111'],true"), "match")
        XCTAssertEqual(result("v4,v4,['::ffff:102:304'],true"), "match")
        XCTAssertEqual(result("v4,v4,v4,false"), "unknown")
        XCTAssertEqual(result("v4,v4,['hidden.local','0.0.0.0','::'],true"), "unknown")
        XCTAssertEqual(result("v4,[],v4,true"), "unknown")
        XCTAssertEqual(result("[],v4,v4,true"), "unknown")
        XCTAssertEqual(result("v4,v4,v6,true"), "unknown")
        XCTAssertEqual(result("v4,v4,[...v4,...v6],true"), "unknown")
        XCTAssertEqual(result("v4,v4,['8.8.8.8'],true"), "risk")
        XCTAssertEqual(result("v4,['8.8.8.8'],['8.8.8.8'],true"), "risk")
    }

    func testPrivateHostAndRelatedAddressesAreRecognized() throws {
        let js = try javascript()
        for address in ["10.0.0.2", "172.31.0.1", "192.168.1.3", "100.64.0.2", "::ffff:10.0.0.2", "fd00::12", "fe80::a"] {
            let result = js.evaluateScript("assess([],[],['\(address)'],false).state")?.toString()
            XCTAssertEqual(result, "risk", address)
        }
        let sample = "a=candidate:7 1 udp 1234 1.2.3.4 11222 typ srflx raddr 192.168.1.1 rport 123"
        let values = js.evaluateScript("candidateAddresses('\(sample)')")?.toArray() as? [String]
        XCTAssertEqual(values, ["1.2.3.4", "192.168.1.1"])
    }
}
