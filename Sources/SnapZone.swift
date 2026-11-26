import AppKit

/// 贴靠分区与目标 frame 计算（全部在 AX/CG 左上原点坐标系里算）
enum SnapZone: Equatable {
    case leftHalf, rightHalf
    case topLeft, topRight, bottomLeft, bottomRight
    case maximize

    /// 阈值常量（可调）
    static let edgeThreshold: CGFloat = 24      // 距左/右/顶边缘
    static let cornerVerticalThreshold: CGFloat = 120 // 距上/下边缘（角落判定）

    /// 分区检测：角落优先于边缘。
    /// - p: 光标 CG 全局坐标（左上原点）
    /// - screenFrame / visibleFrame: 均为 AX 坐标矩形（visibleFrame 已避开菜单栏和 Dock）
    static func detect(at p: CGPoint, screenFrame: CGRect, visibleFrame: CGRect) -> SnapZone? {
        guard screenFrame.contains(p) else { return nil }
        let nearLeft = p.x - screenFrame.minX <= edgeThreshold
        let nearRight = screenFrame.maxX - p.x <= edgeThreshold
        let nearTop = p.y - screenFrame.minY <= edgeThreshold
        let nearBottom = screenFrame.maxY - p.y <= cornerVerticalThreshold
        let nearTopCorner = p.y - screenFrame.minY <= cornerVerticalThreshold

        // 四角 1/4
        if nearLeft && nearTopCorner { return .topLeft }
        if nearRight && nearTopCorner { return .topRight }
        if nearLeft && nearBottom { return .bottomLeft }
        if nearRight && nearBottom { return .bottomRight }
        // 左右半屏
        if nearLeft { return .leftHalf }
        if nearRight { return .rightHalf }
        // 顶部中间 → 最大化
        if nearTop { return .maximize }
        return nil
    }

    /// 目标 frame（AX 坐标）
    func frame(in v: CGRect) -> CGRect {
        let halfW = (v.width / 2).rounded()
        let halfH = (v.height / 2).rounded()
        switch self {
        case .leftHalf:
            return CGRect(x: v.minX, y: v.minY, width: halfW, height: v.height)
        case .rightHalf:
            return CGRect(x: v.minX + halfW, y: v.minY, width: v.width - halfW, height: v.height)
        case .topLeft:
            return CGRect(x: v.minX, y: v.minY, width: halfW, height: halfH)
        case .topRight:
            return CGRect(x: v.minX + halfW, y: v.minY, width: v.width - halfW, height: halfH)
        case .bottomLeft:
            return CGRect(x: v.minX, y: v.minY + halfH, width: halfW, height: v.height - halfH)
        case .bottomRight:
            return CGRect(x: v.minX + halfW, y: v.minY + halfH,
                          width: v.width - halfW, height: v.height - halfH)
        case .maximize:
            return v
        }
    }
}