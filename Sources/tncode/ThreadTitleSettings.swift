struct ThreadTitleSettings: Codable, Equatable {
    var enabled = false
    /// Messages between updates after the first send. Zero generates a title only once.
    var interval = 0
    var model: ModelSettings?
}
