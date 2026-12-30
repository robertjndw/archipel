import Testing
@testable import ArchipelCore

struct RefreshScopeTests {
    @Test func requestsAddUpUntilTheyAreTaken() throws {
        var scope = RefreshScope<Int>()
        #expect(scope.isEmpty)
        scope.add([1])
        scope.add([2])
        let request = scope.take()
        let taken = try #require(request)
        #expect(taken.contains(1) && taken.contains(2) && !taken.contains(3))
        #expect(scope.isEmpty)
        let nothing = scope.take()
        #expect(nothing == nil)
    }

    @Test func everythingIncludesWhatWasNotNamed() throws {
        var scope = RefreshScope<Int>()
        scope.add([1])
        scope.add(nil)
        scope.add([2])
        let request = scope.take()
        let taken = try #require(request)
        #expect(taken.contains(99))
        #expect(!scope.contains(1))
    }

    @Test func askingForNothingInParticularIsNoRequest() {
        var scope = RefreshScope<Int>()
        scope.add([])
        #expect(scope.isEmpty)
    }
}
