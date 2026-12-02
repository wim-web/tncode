import SwiftUI

struct PullRequestMarkdown: View {
    let text: String
    let baseURL: URL

    var body: some View {
        ChatMarkdownView(text: text)
    }
}
