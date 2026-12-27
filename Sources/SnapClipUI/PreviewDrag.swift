import SnapClipCore

enum PreviewDrag: Equatable {
    case file, image, none

    static func payload(for kind: PreviewMediaKind, hasFile: Bool, option: Bool) -> Self {
        switch kind {
        case .image: hasFile && !option ? .file : .image
        case .video: hasFile ? .file : .none
        case .blocked: .none
        }
    }
}
