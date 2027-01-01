import NetBirdKit
import Testing
@testable import Carnelian

struct PortsFieldTests {
    private func one(_ port: Int) -> PortRange { PortRange(start: port, end: port) }

    @Test func thePortsAreRead() {
        for (text, ports) in [
            ("80,443", [one(80), one(443)]), (" 80 - 90 ", [PortRange(start: 80, end: 90)]), ("80, 443, 1000-2000", [one(80), one(443), PortRange(start: 1000, end: 2000)]),
            ("1-65535", [PortRange(start: 1, end: 65535)]), ("80–90", [PortRange(start: 80, end: 90)]), ("٨٠", [one(80)]), ("80,", [one(80)]), ("80,80", [one(80)]),
            ("80，443、22", [one(80), one(443), one(22)]), ("８０－９０", [PortRange(start: 80, end: 90)]), ("80，", [one(80)]),
            ("", []), (" \n", []),
        ] as [(String, [PortRange])] {
            #expect(PortsText.read(text) == .success(ports), "\(text)")
        }
        for (text, problem) in [
            ("0", .outOfRange("0")), ("70000", .outOfRange("70000")), ("80, 1-70000", .outOfRange("1-70000")), ("99999999999999999999", .outOfRange("99999999999999999999")),
            ("90-80", .backwards("90-80")), ("a", .unreadable("a")), ("80 443", .unreadable("80 443")), ("80-", .unreadable("80-")), ("-80", .unreadable("-80")),
            ("1-2-3", .unreadable("1-2-3")), ("80, x", .unreadable("x")), (",", .unreadable(",")), ("，", .unreadable("，")), ("90－80", .backwards("90－80")), ("½", .unreadable("½")),
        ] as [(String, PortsText.Problem)] {
            #expect(PortsText.read(text) == .failure(problem), "\(text)")
        }
    }

    @Test func thePortsOfAPolicyComeBackTheSame() {
        let ports = [one(443), one(80), PortRange(start: 1000, end: 2000)]
        #expect(PortsText.text(ports) == "443, 80, 1000-2000")
        #expect(PortsText.read(PortsText.text(ports)) == .success(ports))
        #expect(PortsText.text([]) == "")
    }

    @Test func narrowerIsWhatLosesAPort() {
        let range = PortRange(start: 80, end: 90), all = [PortRange(start: 1, end: 65535)]
        #expect(PortsText.covers([], [range]) && PortsText.covers([], []) && PortsText.covers(all, []))
        #expect(!PortsText.covers([range], []))
        #expect(PortsText.covers([one(443), range], [one(85)]) && !PortsText.covers([one(85)], [range]))
        #expect(PortsText.covers([PortRange(start: 86, end: 90), PortRange(start: 80, end: 85)], [range]))
        #expect(!PortsText.covers([PortRange(start: 87, end: 90), PortRange(start: 80, end: 85)], [range]))
    }

    @Test func theNamesAreReadWithTheCommaOfAnyKeyboard() {
        for text in ["root,admin", "root，admin", "root、admin", " root　，　admin、", "root\nadmin"] {
            #expect(SSHUsers.only(text).names == ["root", "admin"], "\(text)")
        }
        #expect(SSHUsers.only("，、").names == nil)
    }
}
