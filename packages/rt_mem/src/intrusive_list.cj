// Layer 1a (`rt_mem`) — ZGC-Aligned Intrusive Circular Doubly-Linked List
//
// Direct pure-Cangjie port of OpenJDK ZGC `ZList<T>` & `ZListNode<T>`:
//   - HotSpot ZGC: `reference/jdk/src/hotspot/share/gc/z/zList.hpp:35-125`,
//                  `reference/jdk/src/hotspot/share/gc/z/zList.inline.hpp:24-230`
//   - Cangjie C++: `wt_007_rt_int/runtime/src/Heap/z/zList.hpp:16-109`,
//                  `wt_007_rt_int/runtime/src/Heap/z/zList.inline.hpp:15-230`
//
// Eliminates `std::list` / `ManagedList` (`Common/PageAllocator.h:333-336`) and C++
// template bloat across `ZPageCache`, `MutatorManager`, `Waitqueue`, and `MmapSlabAllocator`.
//
// Self-Linked Unlinked Invariant (`zList.inline.hpp:16-18, 35-40`):
//   An unlinked `IntrusiveNode` ALWAYS points to itself (`next == selfAddr && prev == selfAddr`),
//   enabling O(1) detection of double-insertion and unlinked-removal bugs without extra flags.

package rt_mem

@C
public struct IntrusiveNode {
    public var next: UInt64 = 0u64
    public var prev: UInt64 = 0u64
}

@C
public struct IntrusiveList {
    public var head: IntrusiveNode = IntrusiveNode()
    public var count: UInt64 = 0u64
    public var nodeOffset: UInt64 = 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveNodeAddr(nodePtr: CPointer<IntrusiveNode>): UInt64 {
    return UInt64(nodePtr.toUIntNative())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveNodeFromAddr(addr: UInt64): CPointer<IntrusiveNode> {
    let zero = CPointer<UInt8>()
    return CPointer<IntrusiveNode>(unsafe { zero + Int64(addr) })
}

// Initializes an unlinked node to the ZGC self-linked sentinel state (`next == prev == self`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveNodeInit(nodePtr: CPointer<IntrusiveNode>): Unit {
    let selfAddr = intrusiveNodeAddr(nodePtr)
    var n = IntrusiveNode()
    n.next = selfAddr
    n.prev = selfAddr
    unsafe { nodePtr.write(n) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveNodeIsUnlinked(nodePtr: CPointer<IntrusiveNode>): Bool {
    let selfAddr = intrusiveNodeAddr(nodePtr)
    let n = unsafe { nodePtr.read() }
    return n.next == selfAddr && n.prev == selfAddr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveNodeIsLinked(nodePtr: CPointer<IntrusiveNode>): Bool {
    let selfAddr = intrusiveNodeAddr(nodePtr)
    let n = unsafe { nodePtr.read() }
    return n.next != selfAddr && n.prev != selfAddr && n.next != 0u64 && n.prev != 0u64
}

// Initializes list sentinel head (`head.next == head.prev == &list->head`, `head` @ `+0` of `IntrusiveList`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveListInit(listPtr: CPointer<IntrusiveList>, nodeOffsetBytes: UInt64): Unit {
    let headAddr = UInt64(listPtr.toUIntNative())
    var lst = IntrusiveList()
    lst.head.next = headAddr
    lst.head.prev = headAddr
    lst.count = 0u64
    lst.nodeOffset = nodeOffsetBytes
    unsafe { listPtr.write(lst) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveListSize(listPtr: CPointer<IntrusiveList>): UInt64 {
    return rawReadU64(UInt64(listPtr.toUIntNative()) + 16u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveListIsEmpty(listPtr: CPointer<IntrusiveList>): Bool {
    return rawReadU64(UInt64(listPtr.toUIntNative()) + 16u64) == 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func elemToNodePtr(listPtr: CPointer<IntrusiveList>, elemAddr: UInt64): CPointer<IntrusiveNode> {
    let off = rawReadU64(UInt64(listPtr.toUIntNative()) + 24u64)
    return intrusiveNodeFromAddr(elemAddr + off)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func nodeAddrToElem(listPtr: CPointer<IntrusiveList>, nodeAddr: UInt64): UInt64 {
    let headAddr = UInt64(listPtr.toUIntNative())
    if (nodeAddr == headAddr || nodeAddr == 0u64) {
        return 0u64
    }
    let off = rawReadU64(headAddr + 24u64)
    return nodeAddr - off
}

// Core ZGC link primitive (`zList.inline.hpp:57-73`): inserts unlinked `nodePtr` immediately after `beforePtr`.
// Returns false (fail-closed) if `nodePtr` is not cleanly unlinked.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func intrusiveInsertAfterNode(
    listPtr: CPointer<IntrusiveList>,
    beforePtr: CPointer<IntrusiveNode>,
    nodePtr: CPointer<IntrusiveNode>
): Bool {
    if (!intrusiveNodeIsUnlinked(nodePtr)) {
        return false
    }
    let beforeAddr = intrusiveNodeAddr(beforePtr)
    let nodeAddr = intrusiveNodeAddr(nodePtr)
    var beforeNode = unsafe { beforePtr.read() }
    let afterAddr = beforeNode.next
    let afterPtr = intrusiveNodeFromAddr(afterAddr)

    var newNode = IntrusiveNode()
    newNode.prev = beforeAddr
    newNode.next = afterAddr
    unsafe { nodePtr.write(newNode) }

    beforeNode.next = nodeAddr
    unsafe { beforePtr.write(beforeNode) }

    var afterNode = unsafe { afterPtr.read() }
    afterNode.prev = nodeAddr
    unsafe { afterPtr.write(afterNode) }

    // Update ONLY `count` (+16), never whole-struct `listPtr.write(...)`
    let countAddr = UInt64(listPtr.toUIntNative()) + 16u64
    rawWriteU64(countAddr, rawReadU64(countAddr) + 1u64)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func intrusiveListInsertFirst(listPtr: CPointer<IntrusiveList>, elemAddr: UInt64): Bool {
    let headPtr = CPointer<IntrusiveNode>(listPtr)
    let nodePtr = elemToNodePtr(listPtr, elemAddr)
    return intrusiveInsertAfterNode(listPtr, headPtr, nodePtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func intrusiveListInsertLast(listPtr: CPointer<IntrusiveList>, elemAddr: UInt64): Bool {
    let headPtr = CPointer<IntrusiveNode>(listPtr)
    let tailNodeAddr = unsafe { headPtr.read().prev }
    let nodePtr = elemToNodePtr(listPtr, elemAddr)
    return intrusiveInsertAfterNode(listPtr, intrusiveNodeFromAddr(tailNodeAddr), nodePtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func intrusiveListInsertAfter(
    listPtr: CPointer<IntrusiveList>,
    afterElemAddr: UInt64,
    elemAddr: UInt64
): Bool {
    let afterNodePtr = elemToNodePtr(listPtr, afterElemAddr)
    if (!intrusiveNodeIsLinked(afterNodePtr)) {
        return false
    }
    let nodePtr = elemToNodePtr(listPtr, elemAddr)
    return intrusiveInsertAfterNode(listPtr, afterNodePtr, nodePtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func intrusiveListInsertBefore(
    listPtr: CPointer<IntrusiveList>,
    beforeElemAddr: UInt64,
    elemAddr: UInt64
): Bool {
    let beforeNodePtr = elemToNodePtr(listPtr, beforeElemAddr)
    if (!intrusiveNodeIsLinked(beforeNodePtr)) {
        return false
    }
    let prevAddr = unsafe { beforeNodePtr.read().prev }
    let nodePtr = elemToNodePtr(listPtr, elemAddr)
    return intrusiveInsertAfterNode(listPtr, intrusiveNodeFromAddr(prevAddr), nodePtr)
}

// Core ZGC unlink primitive (`zList.inline.hpp:186-208`): unlinks `elemAddr` and restores self-linked invariant.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func intrusiveListRemove(listPtr: CPointer<IntrusiveList>, elemAddr: UInt64): Bool {
    let nodePtr = elemToNodePtr(listPtr, elemAddr)
    if (!intrusiveNodeIsLinked(nodePtr)) {
        return false
    }
    let node = unsafe { nodePtr.read() }
    let prevPtr = intrusiveNodeFromAddr(node.prev)
    let nextPtr = intrusiveNodeFromAddr(node.next)

    var prevNode = unsafe { prevPtr.read() }
    prevNode.next = node.next
    unsafe { prevPtr.write(prevNode) }

    var nextNode = unsafe { nextPtr.read() }
    nextNode.prev = node.prev
    unsafe { nextPtr.write(nextNode) }

    intrusiveNodeInit(nodePtr)

    let countAddr = UInt64(listPtr.toUIntNative()) + 16u64
    rawWriteU64(countAddr, rawReadU64(countAddr) - 1u64)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveListFirst(listPtr: CPointer<IntrusiveList>): UInt64 {
    let lst = unsafe { listPtr.read() }
    if (lst.count == 0u64) {
        return 0u64
    }
    return nodeAddrToElem(listPtr, lst.head.next)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveListLast(listPtr: CPointer<IntrusiveList>): UInt64 {
    let lst = unsafe { listPtr.read() }
    if (lst.count == 0u64) {
        return 0u64
    }
    return nodeAddrToElem(listPtr, lst.head.prev)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveListNext(listPtr: CPointer<IntrusiveList>, elemAddr: UInt64): UInt64 {
    let nodePtr = elemToNodePtr(listPtr, elemAddr)
    let nextAddr = unsafe { nodePtr.read().next }
    return nodeAddrToElem(listPtr, nextAddr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func intrusiveListPrev(listPtr: CPointer<IntrusiveList>, elemAddr: UInt64): UInt64 {
    let nodePtr = elemToNodePtr(listPtr, elemAddr)
    let prevAddr = unsafe { nodePtr.read().prev }
    return nodeAddrToElem(listPtr, prevAddr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func intrusiveListPopFirst(listPtr: CPointer<IntrusiveList>): UInt64 {
    let firstElem = intrusiveListFirst(listPtr)
    if (firstElem != 0u64) {
        let _ = intrusiveListRemove(listPtr, firstElem)
    }
    return firstElem
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func intrusiveListPopLast(listPtr: CPointer<IntrusiveList>): UInt64 {
    let lastElem = intrusiveListLast(listPtr)
    if (lastElem != 0u64) {
        let _ = intrusiveListRemove(listPtr, lastElem)
    }
    return lastElem
}

// Bidirectional ring integrity verifier (`zList.inline.hpp:21-25`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func intrusiveListVerify(listPtr: CPointer<IntrusiveList>): Bool {
    let headAddr = UInt64(listPtr.toUIntNative())
    let expectedCount = unsafe { listPtr.read().count }
    var curAddr = headAddr
    var steps: UInt64 = 0u64
    while (true) {
        let curNode = unsafe { intrusiveNodeFromAddr(curAddr).read() }
        let nextNode = unsafe { intrusiveNodeFromAddr(curNode.next).read() }
        let prevNode = unsafe { intrusiveNodeFromAddr(curNode.prev).read() }
        if (nextNode.prev != curAddr || prevNode.next != curAddr) {
            return false
        }
        curAddr = curNode.next
        if (curAddr == headAddr) {
            break
        }
        steps = steps + 1u64
        if (steps > expectedCount) {
            return false
        }
    }
    return steps == expectedCount
}
