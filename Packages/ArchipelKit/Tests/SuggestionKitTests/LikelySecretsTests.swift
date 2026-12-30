import Testing
@testable import SuggestionKit

struct LikelySecretsTests {
    @Test(arguments: [".env", "app/.env.local", "prod.env", "certs/server.pem", "my keys/deploy.key", "id_ed25519", ".npmrc", "config/secrets.yml",
                      "infra/main.tfvars", "Credentials.json"])
    func filesThatUsuallyHoldSecrets(path: String) {
        #expect(LikelySecrets.isSecretFile(path))
    }

    @Test(arguments: [".env.example", "env.swift", "Sources/Keychain.swift", "id_ed25519.pub", "secrets.swift", "keyboard.json", "docs/credentials.md", ""])
    func filesThatDoNot(path: String) {
        #expect(!LikelySecrets.isSecretFile(path))
    }

    @Test func aPrivateKeyIsLeftOutEvenWhenItWasCutOff() {
        let key = "-----BEGIN OPENSSH PRIVATE KEY-----\n+b3BlbnNzaC1rZXk\n"
        #expect(LikelySecrets.redacted("+\(key)+-----END OPENSSH PRIVATE KEY-----\n+after") == "+[redacted]\n+after")
        #expect(LikelySecrets.redacted("before\n+\(key)") == "before\n+[redacted]")
    }

    @Test(arguments: ["https://x-access-token:%@github.com/a/b", "url = https://bob:%@github.com", "token:%", "KEY_%", "\"%\"", "(%)", "%"])
    func aTokenIsLeftOutWhateverStandsBeforeIt(text: String) {
        for token in ["ghp_abcdefghijklmnopqrstuvwxyz0123456789", "sk-abcdefghijklmnopqrstuvwxyz", "AKIAABCDEFGHIJKLMNOP"] {
            #expect(LikelySecrets.redacted(text.replacing("%", with: token)) == text.replacing("%", with: "[redacted]"))
        }
    }

    @Test func ordinaryTextIsUntouched() {
        let text = "task-force: sk-learn, ask-me-anything-about-this-long-branch-name, sha 1234567890abcdef1234567890abcdef12345678"
        #expect(LikelySecrets.redacted(text) == text)
    }

    @Test func aRenamedOrQuotedSecretFileIsLeftOut() {
        let renamed = "diff --git a/.env b/settings\nsimilarity index 90%\nrename from .env\nrename to settings\n--- a/.env\n+++ b/settings\n@@ -1 +1 @@\n+A=1\n"
        let quoted = "diff --git \"a/\\303\\244/.env\" \"b/\\303\\244/.env\"\n--- /dev/null\n+++ \"b/\\303\\244/.env\"\n@@ -0,0 +1 @@\n+A=1\n"
        let spaced = "diff --git a/my app/.env b/my app/.env\n--- a/my app/.env\t\n+++ b/my app/.env\t\n@@ -1 +1 @@\n+A=1\n"
        for diff in [renamed, quoted, spaced] {
            let file = ChangeSummary.fileDiffs(diff)[0]
            #expect(!file.contains("A=1") && file.hasSuffix("(contents left out)"), "\(file)")
        }
    }
}
