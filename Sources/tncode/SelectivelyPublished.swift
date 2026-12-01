import Combine

/// `@Published`, except that a write through `_property.quiet` changes the value without telling the views or
/// `$property`. Its owner then calls `objectWillChange.send()` itself when something the views show has changed.
@propertyWrapper
struct SelectivelyPublished<Value> {
    private final class Changes {
        let subject = PassthroughSubject<Value, Never>()
    }

    var quiet: Value
    private let changes = Changes()

    init(wrappedValue: Value) {
        quiet = wrappedValue
    }

    @available(*, unavailable, message: "Only an ObservableObject's property can be SelectivelyPublished.")
    var wrappedValue: Value {
        get { fatalError() }
        set { fatalError() }
    }

    /// The current value, then each published one, as `@Published` sends them.
    var projectedValue: AnyPublisher<Value, Never> {
        changes.subject.prepend(quiet).eraseToAnyPublisher()
    }

    static subscript<Object: ObservableObject>(
        _enclosingInstance object: Object,
        wrapped wrappedKeyPath: ReferenceWritableKeyPath<Object, Value>,
        storage storageKeyPath: ReferenceWritableKeyPath<Object, Self>
    ) -> Value where Object.ObjectWillChangePublisher == ObservableObjectPublisher {
        get { object[keyPath: storageKeyPath].quiet }
        set {
            object.objectWillChange.send()
            object[keyPath: storageKeyPath].changes.subject.send(newValue)
            object[keyPath: storageKeyPath].quiet = newValue
        }
    }
}
