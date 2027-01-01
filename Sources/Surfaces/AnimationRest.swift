import Combine

/// Whether endless animations stand still because the low power mode is active. The app sets it; views observe it.
@MainActor
public final class AnimationRest: ObservableObject {
    public static let shared = AnimationRest()
    @Published public var isResting = false

    private init() {}
}
