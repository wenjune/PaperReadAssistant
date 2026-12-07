import AppKit
import SwiftUI

/// 可以拖动分隔线的上下（或左右）两栏，分隔线的位置按 key 记住：切换标签、换论文、重启之后都保持研究者拖到的位置
struct SplitBox<First: View, Second: View>: View {
    var vertical = true
    /// 记住位置用的键（UserDefaults）
    var key: String
    /// 第一栏默认占的比例
    var fraction: Double = 0.6
    var minFirst: CGFloat = 120
    var minSecond: CGFloat = 140
    @ViewBuilder var first: () -> First
    @ViewBuilder var second: () -> Second

    @State private var dragFrom: Double?
    @State private var live: Double?

    var body: some View {
        GeometryReader { geo in
            let total = vertical ? geo.size.height : geo.size.width
            let saved = UserDefaults.standard.object(forKey: "split:" + key) as? Double ?? fraction
            let f = live ?? saved
            // 窗口变小时两栏都不小于最小尺寸
            let size = min(max(total * f, minFirst), max(minFirst, total - minSecond - 7))
            let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                first().frame(width: vertical ? nil : size, height: vertical ? size : nil)
                handle(total: total, current: f)
                second().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    func handle(total: CGFloat, current: Double) -> some View {
        ZStack {
            if vertical { Divider() } else { Divider().frame(maxHeight: .infinity) }
            Capsule().fill(Color.primary.opacity(0.18)).frame(width: vertical ? 36 : 4, height: vertical ? 4 : 36)
        }
        .frame(width: vertical ? nil : 7, height: vertical ? 7 : nil)
        .frame(maxWidth: vertical ? .infinity : nil, maxHeight: vertical ? nil : .infinity)
        .contentShape(Rectangle())
        .onHover { inside in if inside { (vertical ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push() } else { NSCursor.pop() } }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { v in
                guard total > 0 else { return }
                if dragFrom == nil { dragFrom = current }
                let d = Double((vertical ? v.translation.height : v.translation.width) / total)
                live = min(0.9, max(0.1, (dragFrom ?? current) + d))
            }
            .onEnded { _ in
                if let l = live { UserDefaults.standard.set(l, forKey: "split:" + key) }
                dragFrom = nil
                live = nil
            })
        .help("拖动调整大小，位置会记住")
    }
}
