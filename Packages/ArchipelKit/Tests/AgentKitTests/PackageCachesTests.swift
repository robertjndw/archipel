import Foundation
import SandboxKit
import Testing
@testable import AgentKit

struct PackageCachesTests {
    private let home = "/Users/archipel-test-home"

    private func rules(_ environment: [String: String] = [:]) -> SandboxRules {
        PackageCaches.rules(for: SandboxContext(
            worktree: URL(filePath: "/work/tree"), homeDirectory: URL(filePath: home), environment: environment, userID: 501
        ))
    }

    @Test func everyCacheIsWhereABoundedProcessCanWrite() throws {
        let bounded = SandboxProfile.worktreeRules(worktree: URL(filePath: "/work/tree"), gitDirectory: nil)
        let caches = PackageCaches.environment
        #expect(caches["npm_config_cache"] != nil && caches["GOMODCACHE"] != nil && caches["pnpm_config_store_dir"] != nil)
        for (variable, path) in caches {
            #expect(BoundedLaunch.allowsWrite(to: path, under: bounded), "\(variable)")
        }
    }

    @Test func cargoMayStoreDownloadsButNotItsSettingsSignInsOrPrograms() {
        for (environment, cargo) in [([:], home + "/.cargo"), (["CARGO_HOME": "/cfg/cargo"], "/cfg/cargo")] {
            let rules = rules(environment)
            for path in ["registry/cache/x.crate", "registry/index/x", "git/db/x", ".package-cache", ".package-cache-mutate", ".global-cache"] {
                #expect(BoundedLaunch.allowsWrite(to: "\(cargo)/\(path)", under: rules), "\(path)")
            }
            for path in ["config.toml", "credentials.toml", "bin/cargo", "env", ".package-cache/x"] {
                #expect(!BoundedLaunch.allowsWrite(to: "\(cargo)/\(path)", under: rules), "\(path)")
            }
        }
    }

    @Test func goMayStoreChecksumsButNotPrograms() {
        #expect(BoundedLaunch.allowsWrite(to: home + "/go/pkg/sumdb/sum.golang.org/latest", under: rules()))
        #expect(!BoundedLaunch.allowsWrite(to: home + "/go/bin/tool", under: rules()))
        #expect(BoundedLaunch.allowsWrite(to: "/gopath/pkg/sumdb/x", under: rules(["GOPATH": "/gopath:/other"])))
    }

    @Test func theUsersOwnCachesAndSettingsStayOutOfReach() {
        for path in [".npm/_npx/x", ".npmrc", "Library/pnpm/store/v10/x", ".ssh/config", "Library/Caches/x"] {
            #expect(!BoundedLaunch.allowsWrite(to: "\(home)/\(path)", under: rules()), "\(path)")
        }
    }
}
