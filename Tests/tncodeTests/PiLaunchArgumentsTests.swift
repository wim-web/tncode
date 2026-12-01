import XCTest
@testable import tncode

final class PiLaunchArgumentsTests: XCTestCase {
    func testWordsSplitLikeT3CodesTokenizer() {
        XCTAssertEqual(PiLaunchArguments.tokenize(#"  --skill "my skills" -e 'a b'  --x\ y "" "#),
                       ["--skill", "my skills", "-e", "a b", "--x y", ""])
        XCTAssertEqual(PiLaunchArguments.tokenize(#"--append-system-prompt "say \"hi\" \$HOME""#),
                       ["--append-system-prompt", #"say "hi" $HOME"#])
        XCTAssertEqual(PiLaunchArguments.tokenize(" \n\t"), [])
    }

    func testPiOptionsAndExtensionFlagsPass() throws {
        XCTAssertEqual(try PiLaunchArguments.resolve("--approve --skill=./skills -xt bash --plan --depth fast").get(),
                       ["--approve", "--skill", "./skills", "-xt", "bash", "--plan", "--depth", "fast"])
        XCTAssertEqual(try PiLaunchArguments.resolve("").get(), [])
        // Pi reads `--name=value` it does not know as an extension flag, so it stays whole.
        XCTAssertEqual(try PiLaunchArguments.resolve("--level=2 --no-approve").get(), ["--level=2", "--no-approve"])
    }

    func testArgumentsTncodeDecidesOrCannotPassAreRefused() {
        XCTAssertEqual(PiLaunchArguments.resolve("--approve --model gpt-5"), .failure(.controlled("--model")))
        XCTAssertEqual(PiLaunchArguments.resolve("--thinking=high"), .failure(.controlled("--thinking")))
        XCTAssertEqual(PiLaunchArguments.resolve("--session=abc"), .failure(.controlled("--session")))
        XCTAssertEqual(PiLaunchArguments.resolve("-p"), .failure(.controlled("-p")))
        XCTAssertEqual(PiLaunchArguments.resolve("--skill"), .failure(.needsValue("--skill")))
        XCTAssertEqual(PiLaunchArguments.resolve("-z"), .failure(.unsupported("-z")))
        XCTAssertEqual(PiLaunchArguments.resolve("--approve hello"), .failure(.positional("hello")))
        XCTAssertEqual(PiLaunchArguments.resolve("@notes.md"), .failure(.positional("@notes.md")))
        XCTAssertEqual(PiLaunchArguments.resolve("-- hello"), .failure(.positional(nil)))
    }
}
