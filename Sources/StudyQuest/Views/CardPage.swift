import SwiftUI

/// 随窗口伸缩的分组页面，替代主页面上的 `Form` + `.formStyle(.grouped)`：后者在 macOS 上把内容宽度固定在 600pt。
/// 内容在 1000pt 以内铺满窗口，超出后居中，避免行过长难读。
struct CardPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) { content }
                .frame(maxWidth: 1000, alignment: .leading)
                .padding(20)
                .frame(maxWidth: .infinity)
        }
        .labeledContentStyle(CardLabeledContentStyle())
    }
}

/// 页面里的一组卡片行：可选标题，下面是圆角卡片，行与行之间用分隔线隔开；没有行时不显示卡片。
struct CardSection<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { Text(title).font(.headline).padding(.leading, 2) }
            _VariadicView.Tree(CardRows()) { content }
        }
    }
}

/// 把 `CardSection` 的每个子视图排成一行，行间插分隔线。
private struct CardRows: _VariadicView_MultiViewRoot {
    @ViewBuilder func body(children: _VariadicView.Children) -> some View {
        if !children.isEmpty {
            VStack(spacing: 0) {
                ForEach(children) { child in
                    child
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                    if child.id != children.last?.id { Divider().padding(.horizontal, 10) }
                }
            }
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.08)))
        }
    }
}

/// 卡片行里的 `LabeledContent`：标签靠左，值靠右并用次要颜色，与分组表单一致。
private struct CardLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline) {
            configuration.label
            Spacer(minLength: 16)
            configuration.content
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}
