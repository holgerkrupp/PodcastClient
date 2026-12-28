import Foundation
import SwiftData

enum elements:String, CaseIterable{
    case title, link, description, lastBuildDate, language, trash, pubDate
}

enum PodcastParserError: LocalizedError {
    case notAPodcastFeed
    case couldNotLoad(URL, statusCode: Int, retryAfter: Date? = nil)
    case xmlParserError(Error, line: Int, column: Int)

    var errorDescription: String? {
        switch self {
        case .notAPodcastFeed:
            return String(localized: "This XML document does not look like a podcast feed.")
        case .couldNotLoad(let url, let statusCode, _):
            return String(localized: "Could not load \(url.redactedPodcastURLString). HTTP status \(statusCode).")
        case .xmlParserError(let error, let line, let column):
            return String(localized: "XML parser failed at line \(line), column \(column): \(error.localizedDescription)")
        }
    }
}

struct PodcastFeedDocument: Sendable {
    let data: Data
    let sourceURL: URL
    /// The URL used to request this document. It can contain private-feed
    /// query parameters or HTTP Basic credentials that are absent from the
    /// response's final/canonical URL.
    let requestedURL: URL?

    init(data: Data, sourceURL: URL, requestedURL: URL? = nil) {
        self.data = data
        self.sourceURL = sourceURL
        self.requestedURL = requestedURL
    }
}

/// Immutable transport for a parsed feed. XMLParser builds heterogeneous
/// dictionaries locally, but no mutable `Any` tree crosses into the model
/// actor's commit stage. Unknown parser output fails explicitly rather than
/// silently dropping a tag during conversion.
indirect enum PreparedPodcastFeedValue: Codable, Sendable {
    case string(String)
    case integer(Int)
    case number(Double)
    case boolean(Bool)
    case array([PreparedPodcastFeedValue])
    case object([String: PreparedPodcastFeedValue])
    case optionalTags(PodcastNamespaceOptionalTags)
    case extensionElement(ParsedFeedExtensionElement)
    case externalFile(ExternalFile)

    init(_ value: Any) throws {
        switch value {
        case let value as String: self = .string(value)
        case let value as Bool: self = .boolean(value)
        case let value as Int: self = .integer(value)
        case let value as Double: self = .number(value)
        case let value as PodcastNamespaceOptionalTags: self = .optionalTags(value)
        case let value as ParsedFeedExtensionElement: self = .extensionElement(value)
        case let value as ExternalFile: self = .externalFile(value)
        case let value as [String: Any]:
            self = .object(try value.mapValues { try Self($0) })
        case let value as [Any]:
            self = .array(try value.map { try Self($0) })
        default:
            throw PreparedPodcastFeedError.unsupportedValue(String(describing: type(of: value)))
        }
    }

    var materializedValue: Any {
        switch self {
        case .string(let value): value
        case .integer(let value): value
        case .number(let value): value
        case .boolean(let value): value
        case .array(let value): value.map(\.materializedValue)
        case .object(let value): value.mapValues(\.materializedValue)
        case .optionalTags(let value): value
        case .extensionElement(let value): value
        case .externalFile(let value): value
        }
    }

    var estimatedBytes: Int {
        switch self {
        case .string(let value): value.utf8.count
        case .integer, .number, .boolean: 8
        case .array(let values): values.reduce(0) { $0 + $1.estimatedBytes }
        case .object(let values): values.reduce(0) { $0 + $1.key.utf8.count + $1.value.estimatedBytes }
        case .optionalTags(let value):
            // Namespace trees can be large; use their serialized byte count
            // when deciding whether to spill the prepared payload.
            (try? JSONEncoder().encode(value).count) ?? 0
        case .extensionElement(let value):
            (try? JSONEncoder().encode(value).count) ?? 0
        case .externalFile(let value):
            value.url.utf8.count + (value.fileType?.utf8.count ?? 0)
        }
    }
}

enum PreparedPodcastFeedError: LocalizedError {
    case unsupportedValue(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedValue(let type):
            "Unsupported parsed feed value: \(type)"
        }
    }
}

struct PreparedPodcastFeed: Sendable {
    private final class SpoolFile: @unchecked Sendable {
        let url: URL

        init(url: URL) { self.url = url }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private enum Storage: Sendable {
        case memory([String: PreparedPodcastFeedValue])
        case spool(SpoolFile)
    }

    private let storage: Storage
    let bufferedByteCount: Int
    let isPartial: Bool
    private static let maximumBufferedBytes = 6 * 1024 * 1024

    init(_ parsedFeed: [String: Any]) throws {
        isPartial = parsedFeed["isPartial"] as? Bool == true
        let values = try parsedFeed.mapValues { try PreparedPodcastFeedValue($0) }
        let estimatedBytes = values.reduce(0) { $0 + $1.key.utf8.count + $1.value.estimatedBytes }
        if estimatedBytes <= Self.maximumBufferedBytes {
            storage = .memory(values)
            bufferedByteCount = estimatedBytes
        } else {
            let directory = Self.spoolDirectory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appending(path: UUID().uuidString + ".json")
            try JSONEncoder().encode(values).write(to: url, options: .atomic)
            storage = .spool(SpoolFile(url: url))
            bufferedByteCount = 0
        }
    }

    static var spoolDirectory: URL {
        FileManager.default.temporaryDirectory
            .appending(path: "PodcastClient/PreparedFeeds", directoryHint: .isDirectory)
    }

    /// The spool file is removed when the last copy of this value is released,
    /// including after errors and cancellation. Exposed for lifetime tests.
    var spoolFileURL: URL? {
        if case .spool(let file) = storage { return file.url }
        return nil
    }

    /// A process that is terminated while a large feed waits for the writer
    /// never runs the spool file's `deinit`. Remove such leftovers; files
    /// younger than `age` may still belong to a live refresh.
    @discardableResult
    static func removeStaleSpoolFiles(
        olderThan age: TimeInterval = 24 * 60 * 60,
        now: Date = Date(),
        in directory: URL = spoolDirectory
    ) -> Int {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var removed = 0
        for file in files where file.pathExtension == "json" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            guard now.timeIntervalSince(modified) > age else { continue }
            if (try? fileManager.removeItem(at: file)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// Only the writer reconstructs the parser's legacy import shape.
    var importDictionary: [String: Any] {
        get throws {
            let values: [String: PreparedPodcastFeedValue]
            switch storage {
            case .memory(let buffered): values = buffered
            case .spool(let file):
                values = try JSONDecoder().decode(
                    [String: PreparedPodcastFeedValue].self,
                    from: Data(contentsOf: file.url)
                )
            }
            return values.mapValues(\.materializedValue)
        }
    }
}

/// Safe first-page handoff from endpoint validation to the refresh actor.
/// The resolver's mutable preview model and raw episode dictionaries stay
/// inside its network task; a continuation reconstructs the legacy seed only
/// within the parser or the serialized writer.
struct PreparedPodcastFeedSeed: Sendable {
    let sourceURL: URL
    let feed: PreparedPodcastFeed
    let nextPageURL: URL?
    let isPartial: Bool
    let didStopAtKnownEpisode: Bool

    init(_ seed: PodcastFeedImportSeed) throws {
        sourceURL = seed.sourceURL
        feed = try PreparedPodcastFeed(seed.parsedFeed)
        nextPageURL = seed.nextPageURL
        isPartial = seed.isPartial
        didStopAtKnownEpisode = seed.didStopAtKnownEpisode
    }

    var shouldCommitBeforeContinuation: Bool {
        (nextPageURL != nil && didStopAtKnownEpisode == false) || isPartial
    }

    func matches(_ url: URL) -> Bool {
        sourceURL == url || sourceURL.podcastNonSecretURL == url.podcastNonSecretURL
    }

    func importSeed() throws -> PodcastFeedImportSeed {
        let parsedFeed = try feed.importDictionary
        let episodes = (parsedFeed["episodes"] as? [[String: Any]] ?? [])
            .compactMap(PodcastEpisodeDraft.init(episodeData:))
        let page = PodcastFeedPage(
            parsedFeed: parsedFeed,
            feed: PodcastFeed(url: sourceURL, fetchMetadataIfNeeded: false),
            episodes: episodes,
            extensionElements: [],
            nextPageURL: nextPageURL,
            isPartial: isPartial,
            didStopAtKnownEpisode: didStopAtKnownEpisode
        )
        return PodcastFeedImportSeed(page: page, sourceURL: sourceURL)
    }
}

/// The decoded first page travels with a just-validated feed so subscription
/// can persist it and begin ingestion without another GET or XML parse.
struct PodcastFeedImportSeed: @unchecked Sendable {
    let sourceURL: URL
    let parsedFeed: [String: Any]
    let episodes: [PodcastEpisodeDraft]
    let nextPageURL: URL?
    let isPartial: Bool
    let didStopAtKnownEpisode: Bool

    /// Complete single-page feeds should be applied once after validation.
    /// Paged or capped feeds still benefit from an early durable batch before
    /// the remaining catalogue is fetched.
    var shouldCommitBeforeContinuation: Bool {
        (nextPageURL != nil && didStopAtKnownEpisode == false) || isPartial
    }

    init(page: PodcastFeedPage, sourceURL: URL) {
        self.sourceURL = sourceURL
        self.parsedFeed = page.parsedFeed
        self.episodes = page.episodes
        self.nextPageURL = page.nextPageURL
        self.isPartial = page.isPartial
        self.didStopAtKnownEpisode = page.didStopAtKnownEpisode
    }

    var page: PodcastFeedPage {
        PodcastFeedPage(
            parsedFeed: parsedFeed,
            feed: PodcastFeed(url: sourceURL),
            episodes: episodes,
            extensionElements: [],
            nextPageURL: nextPageURL,
            isPartial: isPartial,
            didStopAtKnownEpisode: didStopAtKnownEpisode
        )
    }

    func matches(_ url: URL) -> Bool {
        sourceURL == url || sourceURL.podcastNonSecretURL == url.podcastNonSecretURL
    }
}

struct KnownPodcastEpisodeIdentifiers: Sendable {
    var guids: Set<String> = []
    var urls: Set<String> = []

    var isEmpty: Bool {
        guids.isEmpty && urls.isEmpty
    }

    /// A refresh imports the newest run of episodes before the first one
    /// already in the library. The validated first-page seed is parsed without
    /// known identifiers, so apply the same boundary before database writes.
    func stoppingAtFirstKnownEpisode(in feed: [String: Any]) -> [String: Any] {
        guard isEmpty == false,
              let episodes = feed["episodes"] as? [[String: Any]],
              let firstKnown = episodes.firstIndex(where: { contains(episodeData: $0) }) else {
            return feed
        }
        var trimmedFeed = feed
        trimmedFeed["episodes"] = Array(episodes[..<firstKnown])
        return trimmedFeed
    }

    func contains(episodeData: [String: Any]) -> Bool {
        let guid = episodeData["guid"] as? String
            ?? episodeData["podcast:guid"] as? String

        if let guid, guid.isEmpty == false, guids.contains(guid) {
            return true
        }

        if let enclosureURL = EpisodeMedia.playableEnclosure(from: episodeData["enclosure"] as? [[String: Any]])?["url"] as? String,
           enclosureURL.isEmpty == false,
           urls.contains(enclosureURL) {
            return true
        }

        if let link = episodeData["link"] as? String,
           link.isEmpty == false,
           urls.contains(link) {
            return true
        }

        return false
    }
}



class PodcastParser:NSObject, XMLParserDelegate{
    
    var episodeDeepLinks: [String] = []
    var maximumEpisodeCount: Int?
    var knownEpisodeIdentifiers = KnownPodcastEpisodeIdentifiers()
    private(set) var parseError: Error?

    var episodeDict = [String: Any]()
    var chapterArray = [Any]()
    var externalFilesArray = [Any]()
    
    
    var enclosureArray = [Any]()
    var episodesArray = [Any]()
    
    var attributes = [String:Any]()
    var podcastDictArr = [String: Any]()
    var tempDict = [String:Any]()
    
    var currentElements:[String] = []
    
    // RFC 5005 paged feed support URLs
    var selfFeedURL: String?
    var selfFeedTitle: String?
    var nextPageURL: String?
    var prevPageURL: String?
    var firstPageURL: String?
    var lastPageURL: String?
    var alternativeFeedArray = [[String: String]]()
    
    var podcastFundingArray = [[String: String]]()
    var episodeFundingArray = [[String: String]]()
    var podcastSocialArray = [[String: Any]]()
    var episodeSocialArray = [[String: Any]]()
    private var currentFundingURL: String = ""
    private var didHitEpisodeLimit = false
    private var didStopAtKnownEpisode = false

    
    var podcastPeopleArray = [[String: Any]]()
    var episodePeopleArray = [[String: Any]]()
    private var currentPerson = [String: Any]()
    private var currentPersonName = ""

    var podcastOptionalTags = PodcastNamespaceOptionalTags()
    var episodeOptionalTags = PodcastNamespaceOptionalTags()
    private var optionalNamespaceNodeStack: [NamespaceNodeBuilder] = []
    private(set) var podcastExtensionElements: [ParsedFeedExtensionElement] = []
    private var episodeExtensionElements: [ParsedFeedExtensionElement] = []
    private var rawNamespaceNodeStack: [RawNamespaceNodeBuilder] = []

    private let optionalNamespaceRootTags: Set<String> = [
        "itunes:category",
        "podcast:alternateEnclosure",
        "podcast:block",
        "podcast:chat",
        "podcast:contentLink",
        "podcast:episode",
        "podcast:image",
        "podcast:images", // deprecated, still stored if present
        "podcast:integrity",
        "podcast:license",
        "podcast:liveItem",
        "podcast:location",
        "podcast:locked",
        "podcast:medium",
        "podcast:podping",
        "podcast:podroll",
        "podcast:publisher",
        "podcast:remoteItem",
        "podcast:season",
        "podcast:soundbite",
        "podcast:source",
        "podcast:trailer",
        "podcast:txt",
        "podcast:updateFrequency",
        "podcast:value",
        "podcast:valueRecipient",
        "podcast:valueTimeSplit"
    ]
    
    private var currentSocial: [String: Any] = [:]
    
    var currentElement:String {
        set {
            currentElements.append(newValue)
        }
        get{
            if let element = currentElements.last{
                return element
            }else{
                return ""
            }
           
        }
    }
    private var currentDepth:Int{
       return  currentElements.count
    }
    var currentValue = ""
    var isHeader:Bool {
        if currentDepth >= 3, currentElements[2] == "item"{
            return false
        }else{
            return true
        }
    }
    
    
    
    
    func parserDidStartDocument(_ parser: XMLParser)  {
        // print("parserDidStartDocument")
        episodeDict.removeAll()
        episodeDeepLinks.removeAll()
        enclosureArray.removeAll()
        episodesArray.removeAll()
        attributes.removeAll()
        podcastDictArr.removeAll()
        tempDict.removeAll()
        currentElements.removeAll()
        currentValue = ""
        externalFilesArray.removeAll()
        
        selfFeedURL = nil
        selfFeedTitle = nil
        nextPageURL = nil
        prevPageURL = nil
        firstPageURL = nil
        lastPageURL = nil
        alternativeFeedArray.removeAll()
        
        podcastFundingArray.removeAll()
        episodeFundingArray.removeAll()
        podcastSocialArray.removeAll()
        episodeSocialArray.removeAll()
        currentSocial.removeAll()
        
        podcastPeopleArray.removeAll()
        episodePeopleArray.removeAll()
        currentPerson.removeAll()
        currentPersonName = ""
        didHitEpisodeLimit = false
        didStopAtKnownEpisode = false
        parseError = nil

        podcastOptionalTags = PodcastNamespaceOptionalTags()
        episodeOptionalTags = PodcastNamespaceOptionalTags()
        optionalNamespaceNodeStack.removeAll()
        podcastExtensionElements.removeAll()
        episodeExtensionElements.removeAll()
        rawNamespaceNodeStack.removeAll()
    }
    
    
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:])  {
        guard Task.isCancelled == false else {
            parser.abortParsing()
            return
        }
        // Reaching the cap is not evidence that the document was truncated.
        // Stop only when another item starts, so an exactly full single-page
        // catalogue can finish normally and clear its completed import retry.
        if (qName ?? elementName) == "item",
           let maximumEpisodeCount, episodesArray.count >= maximumEpisodeCount {
            didHitEpisodeLimit = true
            parser.abortParsing()
            return
        }
       // // print("\(qName ?? "") - \(namespaceURI) - \(elementName)")
        currentValue = ""
        currentElement = qName ?? elementName

        let qualifiedElementName = qName ?? elementName
        let hasNamespace = namespaceURI?.isEmpty == false
            || qualifiedElementName.contains(":")
        if rawNamespaceNodeStack.isEmpty == false || hasNamespace {
            rawNamespaceNodeStack.append(
                RawNamespaceNodeBuilder(
                    namespaceURI: namespaceURI ?? "",
                    qualifiedName: qualifiedElementName,
                    localName: elementName,
                    attributes: attributeDict
                )
            )
        }
        
        // RFC 5005 paged feed support handling of atom:link rels
        if currentElement == "atom:link" || currentElement == "link" {
            if let rel = attributeDict["rel"], let href = attributeDict["href"] {
                switch rel {
                case "self":
                    if isHeader {
                        selfFeedURL = href
                        selfFeedTitle = attributeDict["title"]
                    }
                case "alternate":
                    if isHeader {
                        var alternativeFeed = ["url": href]
                        if let title = attributeDict["title"] {
                            alternativeFeed["title"] = title
                        }
                        if let type = attributeDict["type"] {
                            alternativeFeed["type"] = type
                        }
                        alternativeFeedArray.append(alternativeFeed)
                    }
                case "next":
                    nextPageURL = href
                case "prev":
                    prevPageURL = href
                case "first":
                    firstPageURL = href
                case "last":
                    lastPageURL = href
                default:
                    break
                }
                
                if rel == "http://podlove.org/deep-link", !isHeader {
                    episodeDeepLinks.append(href)
                }
            }
        }
        
        if optionalNamespaceNodeStack.isEmpty && currentElement == "podcast:funding" {
            currentFundingURL = attributeDict["url"] ?? ""
            currentValue = ""
        } else {
            currentFundingURL = ""
        }

        let shouldStartOptionalNamespaceNode: Bool
        if optionalNamespaceNodeStack.isEmpty {
            shouldStartOptionalNamespaceNode = optionalNamespaceRootTags.contains(currentElement)
        } else {
            shouldStartOptionalNamespaceNode = true
        }
        if shouldStartOptionalNamespaceNode {
            let node = NamespaceNodeBuilder(name: currentElement, attributes: attributeDict)
            optionalNamespaceNodeStack.append(node)
        }
        
        if optionalNamespaceNodeStack.isEmpty && currentElement == "podcast:socialInteract" {
            // initialize with required attributes if present; we'll validate on end
            currentSocial = [:]
            if let proto = attributeDict["protocol"] { currentSocial["protocol"] = proto }
            if let uri = attributeDict["uri"] { currentSocial["uri"] = uri }
            if let accountId = attributeDict["accountId"] { currentSocial["accountId"] = accountId }
            if let accountUrl = attributeDict["accountUrl"] { currentSocial["accountUrl"] = accountUrl }
            if let priorityStr = attributeDict["priority"], let priorityInt = Int(priorityStr) {
                currentSocial["priority"] = priorityInt
            }
        } else if optionalNamespaceNodeStack.isEmpty && currentElement == "podcast:person" {
            currentPerson = [:]
            currentPersonName = ""
            if let role = attributeDict["role"] { currentPerson["role"] = role }
            if let href = attributeDict["href"] { currentPerson["href"] = href }
            if let img = attributeDict["img"] { currentPerson["img"] = img }
        } else if currentElement.hasPrefix("podcast:") == false {
            // do nothing
        }
        
        attributes.removeAll()
        

        
        if currentElement == "item" {
            // new PodcastEpisode found
         //   isHeader = false
            episodeDict = [:]
            episodeDeepLinks.removeAll()
            episodeFundingArray.removeAll()
            episodeSocialArray.removeAll()
            episodePeopleArray.removeAll()
            episodeOptionalTags = PodcastNamespaceOptionalTags()
            episodeExtensionElements.removeAll()
        }
        
        if currentElement == "psc:chapters"{
            chapterArray.removeAll()
        }

        if currentDepth > 3, currentElements[2] == "image"{
            tempDict.updateValue(currentValue, forKey: currentElement)
        }
        
        if !attributeDict.isEmpty{
            

            
            if isHeader{
             
                if currentElement == "itunes:image"{
                    
                    currentValue = attributeDict["href"] ?? ""
                    
                    podcastDictArr.updateValue(currentValue, forKey: currentElement)
                    podcastDictArr.updateValue(currentValue, forKey: "coverImage")
                    
                }
          
                attributes = [elementName: attributeDict]
                podcastDictArr.updateValue(attributes, forKey: currentElement)
                

                

            }else{
                
                    
                    
                    switch qName ?? elementName{
                    case "psc:chapter": chapterArray.append(attributeDict)
                    case "enclosure": enclosureArray.append(attributeDict)
                    case "itunes:image": currentValue = attributeDict["href"] ?? ""
                    case "podcast:transcript":
                        if let url = attributeDict["url"] {
                            let newTranscript = ExternalFile(
                                url: url,
                                category: .transcript,
                                source: "feed",
                                fileType: attributeDict["type"]
                            )
                            externalFilesArray.append(newTranscript)
                        }
                    case "podcast:chapters":
                        if let url = attributeDict["url"] {
                            let newFile = ExternalFile(
                                url: url,
                                category: .chapter,
                                source: "feed",
                                fileType: attributeDict["type"]
                            )
                            externalFilesArray.append(newFile)
                        }
                    default:
                        break
                    }
                
            }
        }
    }
    
    
    func parser(_ parser: XMLParser, foundCharacters string: String)  {
        guard Task.isCancelled == false else {
            parser.abortParsing()
            return
        }
        
        if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            currentValue += string
            if currentElement == "podcast:person", optionalNamespaceNodeStack.isEmpty {
                currentPersonName += string
            }
        }
        if let topNode = optionalNamespaceNodeStack.last {
            topNode.value += string
        }
        rawNamespaceNodeStack.last?.value += string
    }
    
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?)  {
        guard Task.isCancelled == false else {
            parser.abortParsing()
            return
        }
        
        
        switch isHeader{
        case true:

            
            if currentDepth > 3, currentElements[2] == "image"{
                
                tempDict.updateValue(currentValue, forKey: elementName)
                
            }else if currentDepth == 3, elementName == "image"{
                podcastDictArr.updateValue(tempDict, forKey: currentElement)
                tempDict.removeAll()
           
            }else{
                podcastDictArr.updateValue(currentValue, forKey: currentElement)
            }
            
        case false:
            // we are not in the header but somewhere deep in the elements belonging to an episode
            

                
                
                switch qName ?? elementName{
              
                    
                case "item":
                    //PodcastEpisode finished
                    //   isHeader = true // go back to header Level
                    episodeDict.updateValue(externalFilesArray, forKey: "transcripts") // to be removed in the future
                    episodeDict.updateValue(externalFilesArray, forKey: "externalFiles")
                    episodeDict.updateValue(episodeDeepLinks, forKey: "deepLinks")
                    if !episodeFundingArray.isEmpty {
                        episodeDict.updateValue(episodeFundingArray, forKey: "funding")
                        episodeFundingArray.removeAll()
                    }
                    if !episodeSocialArray.isEmpty {
                        episodeDict.updateValue(episodeSocialArray, forKey: "socialInteract")
                        episodeSocialArray.removeAll()
                    }
                    if !episodePeopleArray.isEmpty {
                        episodeDict.updateValue(episodePeopleArray, forKey: "people")
                        episodePeopleArray.removeAll()
                    }
                    if episodeOptionalTags.isEmpty == false {
                        episodeDict.updateValue(episodeOptionalTags, forKey: "optionalTags")
                        episodeOptionalTags = PodcastNamespaceOptionalTags()
                    }
                    if episodeExtensionElements.isEmpty == false {
                        episodeDict.updateValue(
                            episodeExtensionElements,
                            forKey: "rawExtensionElements"
                        )
                    }
                    episodeDeepLinks.removeAll()
                    if knownEpisodeIdentifiers.isEmpty == false,
                       PodcastEpisodeDraft(episodeData: episodeDict) != nil,
                       knownEpisodeIdentifiers.contains(episodeData: episodeDict) {
                        didStopAtKnownEpisode = true
                        enclosureArray.removeAll()
                        externalFilesArray.removeAll()
                        if currentElements.count > 0 {
                            currentElements.removeLast()
                        }
                        parser.abortParsing()
                        return
                    }

                    episodesArray.append(episodeDict) // add the episode dictionary to the Podcast Dictionary
                    enclosureArray.removeAll()
                    externalFilesArray.removeAll()
                    
                     
                case "psc:chapters":
                    // list of chapters is finished
                    episodeDict.updateValue(chapterArray, forKey: currentElement) // add all chapters to the Episode
                    chapterArray.removeAll() // remove all chapters from the chapter Array
                case "encoded", "content:encoded":
                    // the content of the blogpost is in the item "content:encoded" to make it better readable, I'm using a dedicated case
                    episodeDict.updateValue(currentValue, forKey: "content")
                case "enclosure":
                    episodeDict.updateValue(enclosureArray, forKey: currentElement)

                default:
                    // add the value of the current Element to the Episode
                    episodeDict.updateValue(currentValue, forKey: currentElement)
                    
                }
            
        }

        if elementName == "podcast:funding", optionalNamespaceNodeStack.isEmpty {
            let fundingDict = ["url": currentFundingURL, "label": currentValue.trimmingCharacters(in: .whitespacesAndNewlines)]
            if isHeader {
                podcastFundingArray.append(fundingDict)
            } else {
                episodeFundingArray.append(fundingDict)
            }
            currentFundingURL = ""
        }
        if elementName == "podcast:socialInteract", optionalNamespaceNodeStack.isEmpty {
            // Only append if required fields exist
            if let _ = currentSocial["protocol"], let _ = currentSocial["uri"] {
                if isHeader {
                    podcastSocialArray.append(currentSocial)
                } else {
                    episodeSocialArray.append(currentSocial)
                }
            }
            currentSocial.removeAll()
        }
        if elementName == "podcast:person", optionalNamespaceNodeStack.isEmpty {
            let name = currentPersonName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                var dict = currentPerson
                dict["name"] = name
                if isHeader {
                    podcastPeopleArray.append(dict)
                } else {
                    episodePeopleArray.append(dict)
                }
            }
            currentPerson.removeAll()
            currentPersonName = ""
        }

        let closedElementName = qName ?? elementName
        if let topNode = optionalNamespaceNodeStack.last, topNode.name == closedElementName {
            let completedNode = optionalNamespaceNodeStack.removeLast().build()
            if let parentNode = optionalNamespaceNodeStack.last {
                parentNode.children.append(completedNode)
            } else if isHeader {
                podcastOptionalTags.append(completedNode)
            } else {
                episodeOptionalTags.append(completedNode)
            }
        }

        if let topNode = rawNamespaceNodeStack.last,
           topNode.qualifiedName == closedElementName {
            let completedBuilder = rawNamespaceNodeStack.removeLast()
            let completedNode = completedBuilder.buildNode()
            if let parent = rawNamespaceNodeStack.last {
                parent.children.append(completedNode)
            } else {
                let element = ParsedFeedExtensionElement(
                    namespaceURI: completedBuilder.namespaceURI,
                    qualifiedName: completedBuilder.qualifiedName,
                    localName: completedBuilder.localName,
                    node: completedNode
                )
                if isHeader {
                    podcastExtensionElements.append(element)
                } else {
                    episodeExtensionElements.append(element)
                }
            }
        }

        if currentElements.count > 0{
            currentElements.removeLast()

        }
    }
    
    
    func parserDidEndDocument(_ parser: XMLParser)   {
        podcastDictArr.updateValue(episodesArray, forKey: "episodes")
        if let selfFeedURL {
            podcastDictArr.updateValue(selfFeedURL, forKey: "selfURL")
        }
        if let selfFeedTitle {
            podcastDictArr.updateValue(selfFeedTitle, forKey: "selfTitle")
        }
        if alternativeFeedArray.isEmpty == false {
            podcastDictArr.updateValue(alternativeFeedArray, forKey: "alternativeFeeds")
        }
        if !podcastFundingArray.isEmpty {
            podcastDictArr.updateValue(podcastFundingArray, forKey: "funding")
        }
        if !podcastSocialArray.isEmpty {
            podcastDictArr.updateValue(podcastSocialArray, forKey: "socialInteract")
        }
        if !podcastPeopleArray.isEmpty {
            podcastDictArr.updateValue(podcastPeopleArray, forKey: "people")
        }
        if podcastOptionalTags.isEmpty == false {
            podcastDictArr.updateValue(podcastOptionalTags, forKey: "optionalTags")
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        self.parseError = parseError
    }

    
}

private final class NamespaceNodeBuilder {
    let name: String
    var value: String = ""
    var attributes: [String: String]
    var children: [NamespaceNode] = []

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    func build() -> NamespaceNode {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return NamespaceNode(
            name: name,
            value: trimmed.isEmpty ? nil : trimmed,
            attributes: attributes,
            children: children
        )
    }
}

private final class RawNamespaceNodeBuilder {
    let namespaceURI: String
    let qualifiedName: String
    let localName: String
    var value = ""
    var attributes: [String: String]
    var children: [NamespaceNode] = []

    init(
        namespaceURI: String,
        qualifiedName: String,
        localName: String,
        attributes: [String: String]
    ) {
        self.namespaceURI = namespaceURI
        self.qualifiedName = qualifiedName
        self.localName = localName
        self.attributes = attributes
    }

    func buildNode() -> NamespaceNode {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return NamespaceNode(
            name: qualifiedName,
            value: trimmed.isEmpty ? nil : trimmed,
            attributes: attributes,
            children: children
        )
    }
}


// MARK: - RFC 5005 Paged Feed Aggregation

extension PodcastParser {
    private struct FeedParseAttempt {
        let parser: PodcastParser
        let xmlParser: XMLParser
        let parsedSuccessfully: Bool

        var didIntentionallyStop: Bool {
            parser.didHitEpisodeLimit
                || parser.didStopAtKnownEpisode
                || (
                    (error as NSError?)?.domain == XMLParser.errorDomain
                        && (error as NSError?)?.code == 111
                )
        }

        var isAcceptable: Bool {
            parsedSuccessfully || didIntentionallyStop
        }

        var error: Error? {
            parser.parseError ?? xmlParser.parserError
        }

        var isXMLSyntaxFailure: Bool {
            guard let error else { return false }
            let nsError = error as NSError
            return nsError.domain == XMLParser.errorDomain && nsError.code != 111
        }
    }

    private static func attemptParse(
        data: Data,
        maximumEpisodes: Int?,
        knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers
    ) -> FeedParseAttempt {
        let parser = PodcastParser()
        parser.maximumEpisodeCount = maximumEpisodes
        parser.knownEpisodeIdentifiers = knownEpisodeIdentifiers

        let xmlParser = XMLParser(data: data)
        xmlParser.shouldProcessNamespaces = true
        xmlParser.delegate = parser

        return FeedParseAttempt(
            parser: parser,
            xmlParser: xmlParser,
            parsedSuccessfully: xmlParser.parse()
        )
    }

    private static func parserError(for attempt: FeedParseAttempt) -> PodcastParserError {
        if let error = attempt.error {
            return .xmlParserError(
                error,
                line: attempt.xmlParser.lineNumber,
                column: attempt.xmlParser.columnNumber
            )
        }
        return .notAPodcastFeed
    }

    private static func recordSuccessfulRepair(
        _ repair: PodcastFeedXMLRepairResult,
        originalAttempt: FeedParseAttempt
    ) {
        let errorCode = (originalAttempt.error as NSError?)?.code ?? 0
        CrashBreadcrumbs.shared.record(
            "feed_xml_repaired",
            details: "errorCode=\(errorCode) line=\(originalAttempt.xmlParser.lineNumber) column=\(originalAttempt.xmlParser.columnNumber) bareAmpersands=\(repair.bareAmpersands) escapedLessThan=\(repair.escapedLessThan) attributeQuotes=\(repair.attributeQuotes) invalidControls=0"
        )
    }

    static func downloadFeed(
        from url: URL,
        profile: PodcastAccessProfile? = nil,
        client: PodcastHTTPClient = .shared
    ) async throws -> PodcastFeedDocument {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await client.data(for: url, profile: profile)
        } catch let error as PodcastHTTPError {
            throw PodcastParserError.couldNotLoad(
                error.url,
                statusCode: error.statusCode ?? 0,
                retryAfter: error.retryAfter
            )
        }
        return PodcastFeedDocument(
            data: data,
            sourceURL: response.url ?? url,
            requestedURL: url
        )
    }

    static func fetchPage(
        from url: URL,
        maximumEpisodes: Int? = nil,
        knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers = KnownPodcastEpisodeIdentifiers(),
        profile: PodcastAccessProfile? = nil,
        client: PodcastHTTPClient = .shared
    ) async throws -> PodcastFeedPage {
        let document = try await downloadFeed(from: url, profile: profile, client: client)
        return try await parsePage(
            from: document,
            maximumEpisodes: maximumEpisodes,
            knownEpisodeIdentifiers: knownEpisodeIdentifiers
        )
    }

    static func parsePage(
        from document: PodcastFeedDocument,
        maximumEpisodes: Int? = nil,
        knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers = KnownPodcastEpisodeIdentifiers()
    ) async throws -> PodcastFeedPage {
        let parseTask = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let originalAttempt = attemptParse(
                data: document.data,
                maximumEpisodes: maximumEpisodes,
                knownEpisodeIdentifiers: knownEpisodeIdentifiers
            )
            try Task.checkCancellation()
            let parser: PodcastParser

            if originalAttempt.isAcceptable {
                parser = originalAttempt.parser
            } else {
                let originalError = parserError(for: originalAttempt)
                guard originalAttempt.isXMLSyntaxFailure,
                      let repair = PodcastFeedXMLRepairer.repairIfNeeded(from: document.data)
                else {
                    throw originalError
                }

                let repairedAttempt = attemptParse(
                    data: repair.data,
                    maximumEpisodes: maximumEpisodes,
                    knownEpisodeIdentifiers: knownEpisodeIdentifiers
                )
                try Task.checkCancellation()
                guard repairedAttempt.isAcceptable else {
                    throw originalError
                }

                recordSuccessfulRepair(repair, originalAttempt: originalAttempt)
                parser = repairedAttempt.parser
            }

            guard parser.podcastDictArr.isEmpty == false else {
                throw PodcastParserError.notAPodcastFeed
            }
            try Task.checkCancellation()

            var parsedFeed = parser.podcastDictArr
            parsedFeed["episodes"] = parser.episodesArray
            if let selfFeedURL = parser.selfFeedURL {
                parsedFeed["selfURL"] = selfFeedURL
            }
            if let selfFeedTitle = parser.selfFeedTitle {
                parsedFeed["selfTitle"] = selfFeedTitle
            }
            if parser.alternativeFeedArray.isEmpty == false {
                parsedFeed["alternativeFeeds"] = parser.alternativeFeedArray
            }
            if !parser.podcastFundingArray.isEmpty {
                parsedFeed["funding"] = parser.podcastFundingArray
            }
            if !parser.podcastSocialArray.isEmpty {
                parsedFeed["socialInteract"] = parser.podcastSocialArray
            }
            if !parser.podcastPeopleArray.isEmpty {
                parsedFeed["people"] = parser.podcastPeopleArray
            }
            if parser.podcastOptionalTags.isEmpty == false {
                parsedFeed["optionalTags"] = parser.podcastOptionalTags
            }
            parsedFeed["rawExtensionElements"] = parser.podcastExtensionElements
            let podcastFeed = PodcastFeed(url: document.sourceURL, fetchMetadataIfNeeded: false)
            podcastFeed.apply(
                parsedFeed: parsedFeed,
                fallbackURL: document.sourceURL,
                preservingAccessFrom: document.requestedURL
            )

            let episodes = (parsedFeed["episodes"] as? [[String: Any]] ?? [])
                .compactMap(PodcastEpisodeDraft.init(episodeData:))

            let nextPageURL = parser.nextPageURL
                .flatMap { URL(string: $0, relativeTo: document.sourceURL)?.absoluteURL }
                .map { $0.preservingFeedAccessComponents(from: document.requestedURL ?? document.sourceURL) }

            return PodcastFeedPage(
                parsedFeed: parsedFeed,
                feed: podcastFeed,
                episodes: episodes,
                extensionElements: parser.podcastExtensionElements,
                nextPageURL: nextPageURL,
                // Stopping at a previously known episode is the normal fast path
                // for a refresh. Only a hard episode cap makes the page incomplete.
                isPartial: parser.didHitEpisodeLimit,
                didStopAtKnownEpisode: parser.didStopAtKnownEpisode
            )
        }
        return try await withTaskCancellationHandler {
            try await parseTask.value
        } onCancel: {
            parseTask.cancel()
        }
    }

    /// Fetches and aggregates all podcast data and episodes from all paged feed documents, following RFC 5005.
    /// - Parameter url: The URL of the first (or any) feed page.
    /// - Returns: The merged podcast dictionary with all episodes.
    static func prepareAllPages(
        from url: URL,
        knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers = KnownPodcastEpisodeIdentifiers(),
        profile: PodcastAccessProfile? = nil,
        firstPage: PreparedPodcastFeedSeed? = nil,
        startingAt: URL? = nil,
        client: PodcastHTTPClient = .shared
    ) async throws -> PreparedPodcastFeed {
        let decodedFirstPage = try firstPage?.importSeed()
        let parsed = try await fetchAllPages(
            from: url,
            knownEpisodeIdentifiers: knownEpisodeIdentifiers,
            profile: profile,
            firstPage: decodedFirstPage,
            startingAt: startingAt,
            client: client
        )
        try Task.checkCancellation()
        return try PreparedPodcastFeed(parsed)
    }

    static func fetchAllPages(
        from url: URL,
        knownEpisodeIdentifiers: KnownPodcastEpisodeIdentifiers = KnownPodcastEpisodeIdentifiers(),
        profile: PodcastAccessProfile? = nil,
        firstPage: PodcastFeedImportSeed? = nil,
        startingAt: URL? = nil,
        maximumPages: Int = 100,
        maximumEpisodes: Int = 5_000,
        client: PodcastHTTPClient = .shared
    ) async throws -> [String: Any] {
        print("fetching all pages from: \(url.redactedPodcastURLString)")
        var nextURL: URL? = startingAt ?? url
        var allEpisodes: [Any] = []
        var podcastHeader: [String: Any] = [:]
        var seenFirstHeader = false
        var visitedPageKeys = Set<String>()
        let pageLimit = max(1, maximumPages)
        let episodeLimit = max(1, maximumEpisodes)
        var stoppedAtLimit = false
        var stoppedAtKnownEpisode = false
        var resumeURL: URL?
        while let currentURL = nextURL {
            try Task.checkCancellation()
            let pageKey = currentURL.podcastPageTraversalKey
            guard visitedPageKeys.insert(pageKey).inserted else {
                CrashBreadcrumbs.shared.record("feed_pagination_stopped", details: "reason=cycle pages=\(visitedPageKeys.count)")
                stoppedAtLimit = true
                break
            }
            guard visitedPageKeys.count <= pageLimit, allEpisodes.count < episodeLimit else {
                CrashBreadcrumbs.shared.record("feed_pagination_stopped", details: "reason=limit pages=\(visitedPageKeys.count) episodes=\(allEpisodes.count)")
                stoppedAtLimit = true
                resumeURL = currentURL
                break
            }
            let page: PodcastFeedPage
            if visitedPageKeys.count == 1,
               let firstPage,
               firstPage.matches(currentURL) {
                page = firstPage.page
            } else {
                do {
                    page = try await fetchPage(
                        from: currentURL,
                        maximumEpisodes: max(1, episodeLimit - allEpisodes.count),
                        knownEpisodeIdentifiers: knownEpisodeIdentifiers,
                        profile: profile,
                        client: client
                    )
                    try Task.checkCancellation()
                } catch {
                    if error is CancellationError {
                        throw error
                    }
                    // Keep already parsed pages importable. The caller commits
                    // this partial batch and resumes from the failed page URL.
                    guard allEpisodes.isEmpty == false else { throw error }
                    stoppedAtLimit = true
                    resumeURL = currentURL
                    CrashBreadcrumbs.shared.record(
                        "feed_pagination_stopped",
                        details: "reason=page_fetch_failed page=\(visitedPageKeys.count)"
                    )
                    break
                }
            }
            // On the first page, get header
            if !seenFirstHeader {
                podcastHeader = page.parsedFeed
                seenFirstHeader = true
            }
            // Always append episodes
            let remaining = max(0, episodeLimit - allEpisodes.count)
            allEpisodes.append(contentsOf: page.episodes.prefix(remaining).map(\.rawEpisodeData))
            let pageWasTruncated = page.isPartial || page.episodes.count > remaining
            if pageWasTruncated {
                stoppedAtLimit = true
                // RFC 5005 page links are the only safe durable checkpoint. If
                // the current page exceeded the cap, continue at its next page
                // when available instead of retrying the same capped document.
                resumeURL = page.nextPageURL
            }
            // Advance to next page if present
            if pageWasTruncated {
                nextURL = nil
            } else if page.didStopAtKnownEpisode {
                stoppedAtKnownEpisode = true
                nextURL = nil
            } else if allEpisodes.count < episodeLimit, visitedPageKeys.count < pageLimit, let next = page.nextPageURL {
                nextURL = next
            } else if let next = page.nextPageURL {
                stoppedAtLimit = true
                resumeURL = next
                nextURL = nil
            } else {
                nextURL = nil
            }
        }
        // Merge all episodes
        podcastHeader["episodes"] = allEpisodes
        if stoppedAtKnownEpisode {
            // The matched episode is deliberately excluded from the import
            // list, but its presence verifies a redirected podcast feed.
            podcastHeader["didStopAtKnownEpisode"] = true
        }
        if stoppedAtLimit {
            podcastHeader["isPartial"] = true
            if let resumeURL { podcastHeader["resumeURL"] = resumeURL.absoluteString }
        }
        return podcastHeader
    }
}
