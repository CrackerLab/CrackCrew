struct ContextCompressionBatches: IteratorProtocol {
    private var remaining: ArraySlice<ChatMessage>
    private var currentLine: Substring = ""
    private let batchSize = 6_000

    init(messages: [ChatMessage]) {
        remaining = messages[...]
    }

    mutating func next() -> String? {
        var batch = ""
        var available = batchSize
        while available > 0 {
            if currentLine.isEmpty {
                guard let message = remaining.popFirst() else { break }
                currentLine = "[\(message.senderName)]：\(message.content)\n\n"[...]
            }
            let stop = currentLine.index(currentLine.startIndex, offsetBy: available,
                                         limitedBy: currentLine.endIndex) ?? currentLine.endIndex
            let part = currentLine[..<stop]
            batch.append(contentsOf: part)
            available -= part.count
            currentLine = currentLine[stop...]
        }
        return batch.isEmpty ? nil : batch
    }
}
