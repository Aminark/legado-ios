import Foundation
import Kanna
import SwiftSoup

/// Thread-safe, O(1) bounded LRU cache for parsed rule plans, selectors,
/// JSONPath chains, and catalog projections.
final class BoundedLRUCache<Key: Hashable & Sendable, Value>: @unchecked Sendable {
    private final class Node {
        let key: Key
        var value: Value
        var prev: Node?
        var next: Node?

        init(key: Key, value: Value) {
            self.key = key
            self.value = value
        }
    }

    private let capacity: Int
    private let lock = NSLock()
    private var storage: [Key: Node] = [:]
    private var head: Node?
    private var tail: Node?

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        self.storage.reserveCapacity(min(capacity, 256))
    }

    func value(forKey key: Key) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard let node = storage[key] else { return nil }
        moveToFront(node)
        return node.value
    }

    func insert(_ value: Value, forKey key: Key) {
        lock.lock()
        defer { lock.unlock() }
        if let existing = storage[key] {
            existing.value = value
            moveToFront(existing)
            return
        }
        let node = Node(key: key, value: value)
        storage[key] = node
        insertAtFront(node)
        if storage.count > capacity, let evicted = tail {
            remove(evicted)
            storage.removeValue(forKey: evicted.key)
        }
    }

    func value(forKey key: Key, compute: () throws -> Value) rethrows -> Value {
        if let hit = value(forKey: key) { return hit }
        let computed = try compute()
        insert(computed, forKey: key)
        return computed
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        storage.removeAll(keepingCapacity: false)
        head = nil
        tail = nil
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    private func insertAtFront(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil { tail = node }
    }

    private func moveToFront(_ node: Node) {
        guard head !== node else { return }
        remove(node)
        insertAtFront(node)
    }

    private func remove(_ node: Node) {
        if let prev = node.prev {
            prev.next = node.next
        } else {
            head = node.next
        }
        if let next = node.next {
            next.prev = node.prev
        } else {
            tail = node.prev
        }
        node.prev = nil
        node.next = nil
    }
}

/// Thread-local parsed HTML/XPath DOM cache.
/// Both SwiftSoup nodes and Kanna's underlying libxml2 documents are single-thread
/// affine; keeping a small bounded LRU cache per worker thread eliminates redundant
/// DOM parsing across multi-field page/item extractions with zero lock contention
/// or cross-thread pointer aliasing.
final class ThreadLocalDOMCache {
    private struct SoupKey: Hashable {
        let html: String
        let baseURL: String
        let isFragment: Bool
    }

    private struct SoupEntry {
        let key: SoupKey
        let element: Element
        let cost: Int
    }

    private struct KannaEntry {
        let html: String
        let document: any HTMLDocument
        let cost: Int
    }

    private static let threadDictionaryKey = "com.epiboly.legado.RuleEngine.ThreadLocalDOMCache"
    private static let maxEntriesPerKind = 16
    private static let maxSingleDocumentBytes = 2 * 1_024 * 1_024
    private static let maxTotalBytesPerKind = 6 * 1_024 * 1_024

    private var soupEntries: [SoupEntry] = []
    private var soupBytes = 0
    private var kannaEntries: [KannaEntry] = []
    private var kannaBytes = 0

    private(set) var soupHits = 0
    private(set) var soupMisses = 0
    private(set) var kannaHits = 0
    private(set) var kannaMisses = 0

    static var current: ThreadLocalDOMCache {
        let dict = Thread.current.threadDictionary
        if let existing = dict[threadDictionaryKey] as? ThreadLocalDOMCache {
            return existing
        }
        let created = ThreadLocalDOMCache()
        dict[threadDictionaryKey] = created
        return created
    }

    static func releaseCurrent() {
        Thread.current.threadDictionary.removeObject(forKey: threadDictionaryKey)
    }

    func soupElement(
        html: String,
        baseURL: String,
        isFragment: Bool,
        parse: () throws -> Element
    ) throws -> Element {
        let cost = html.utf8.count
        guard cost <= Self.maxSingleDocumentBytes else {
            soupMisses += 1
            return try parse()
        }
        let key = SoupKey(html: html, baseURL: baseURL, isFragment: isFragment)
        if let idx = soupEntries.firstIndex(where: { $0.key == key }) {
            soupHits += 1
            let hit = soupEntries.remove(at: idx)
            soupEntries.append(hit)
            return hit.element
        }
        soupMisses += 1
        let element = try parse()
        soupEntries.append(SoupEntry(key: key, element: element, cost: cost))
        soupBytes += cost
        while soupEntries.count > Self.maxEntriesPerKind || soupBytes > Self.maxTotalBytesPerKind {
            let removed = soupEntries.removeFirst()
            soupBytes -= removed.cost
        }
        return element
    }

    func kannaDocument(
        html: String,
        parse: () throws -> any HTMLDocument
    ) throws -> any HTMLDocument {
        let cost = html.utf8.count
        guard cost <= Self.maxSingleDocumentBytes else {
            kannaMisses += 1
            return try parse()
        }
        if let idx = kannaEntries.firstIndex(where: { $0.html == html }) {
            kannaHits += 1
            let hit = kannaEntries.remove(at: idx)
            kannaEntries.append(hit)
            return hit.document
        }
        kannaMisses += 1
        let document = try parse()
        kannaEntries.append(KannaEntry(html: html, document: document, cost: cost))
        kannaBytes += cost
        while kannaEntries.count > Self.maxEntriesPerKind || kannaBytes > Self.maxTotalBytesPerKind {
            let removed = kannaEntries.removeFirst()
            kannaBytes -= removed.cost
        }
        return document
    }

    func reset() {
        soupEntries.removeAll()
        soupBytes = 0
        kannaEntries.removeAll()
        kannaBytes = 0
        soupHits = 0
        soupMisses = 0
        kannaHits = 0
        kannaMisses = 0
    }
}
