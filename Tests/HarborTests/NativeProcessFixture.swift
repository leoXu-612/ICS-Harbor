import Foundation
import XCTest

// A copied system executable can be killed after launch on hosted macOS.
// Build a local child and wait for its own signal before sampling its PID.
func startNativeWineFixture(at executable: URL) throws -> Process {
    let source = executable.appendingPathExtension("c")
    try """
    #include <unistd.h>
    int main(void) {
        if (write(STDOUT_FILENO, "R", 1) != 1) return 1;
        sleep(60);
        return 0;
    }
    """.write(to: source, atomically: true, encoding: .utf8)
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
    compiler.arguments = [source.path, "-o", executable.path]
    try compiler.run()
    compiler.waitUntilExit()
    XCTAssertEqual(compiler.terminationStatus, 0)

    let ready = Pipe()
    let child = Process()
    child.executableURL = executable
    child.standardOutput = ready
    child.environment = [:]
    try child.run()
    XCTAssertEqual(ready.fileHandleForReading.readData(ofLength: 1), Data("R".utf8))
    return child
}
