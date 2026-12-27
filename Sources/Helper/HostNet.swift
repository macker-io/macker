import Darwin
import Foundation
import HelperSupport

final class HostNet: @unchecked Sendable {
    private var routes: [String: Set<String>] = [:]

    func apply(_ command: ValidatedHelperRequest) throws -> (fd: Int32, name: String)? {
        switch command {
        case .ping:
            return nil
        case .attach(let address, let peer, let prefix, let extraRoutes):
            let opened = try UtunControl.open()
            do {
                try HostNetCommands.configure(
                    interface: opened.name,
                    address: address,
                    peer: peer,
                    prefix: prefix
                )
                var applied: Set<String> = []
                for subnet in extraRoutes {
                    try HostNetCommands.addRoute(interface: opened.name, subnet: subnet)
                    applied.insert(subnet)
                }
                routes[opened.name] = applied
                return opened
            } catch {
                Darwin.close(opened.fd)
                throw error
            }
        case .addRoute(let interface, let subnet):
            guard routes[interface] != nil else {
                throw HelperError.invalidRequest("interface \(interface) is not owned by this helper")
            }
            try HostNetCommands.addRoute(interface: interface, subnet: subnet)
            routes[interface, default: []].insert(subnet)
            return nil
        case .addAddress(let interface, let address, let peer, let prefix):
            guard routes[interface] != nil else {
                throw HelperError.invalidRequest("interface \(interface) is not owned by this helper")
            }
            try HostNetCommands.addAddress(
                interface: interface,
                address: address,
                peer: peer,
                prefix: prefix
            )
            return nil
        case .teardown(let interface):
            guard let existing = routes.removeValue(forKey: interface) else {
                throw HelperError.invalidRequest("interface \(interface) is not owned by this helper")
            }
            for subnet in existing {
                try? HostNetCommands.deleteRoute(subnet: subnet)
            }
            return nil
        }
    }
}
