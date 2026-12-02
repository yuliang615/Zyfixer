import Foundation
import Contacts
import ObjectiveC
import SQLite3
import ZyfixerCore

enum AddressBookFile {

    static var problem: String? {
        lock.lock(); defer { lock.unlock() }; return lastProblem
    }

    static func install(report: @escaping (String) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !installed else { return }
        installed = true
        reporter = report
        guard AppleEngineRuntime.loadCoreChineseEngine() else {
            lastProblem = "無法載入系統中文輸入引擎"
            report("通訊錄：\(lastProblem!)")
            return
        }
        guard let readerClass: AnyClass = NSClassFromString("CIMContactsReader") else {
            lastProblem = "找不到系統通訊錄讀取元件（CIMContactsReader）"
            report("通訊錄：\(lastProblem!)")
            return
        }
        let getter = NSSelectorFromString("contactStore")
        if class_getInstanceMethod(readerClass, getter) != nil {
            let block: @convention(block) (AnyObject) -> AnyObject = { _ in store }
            class_replaceMethod(readerClass, getter, imp_implementationWithBlock(block), "@@:")
            return
        }
        let pairs = NSSelectorFromString("contactsNamePhoneticPairsFromInputMode:completionHandler:")
        if class_getInstanceMethod(readerClass, pairs) != nil {
            let empty: @convention(block) (AnyObject, AnyObject?, (@convention(block) (NSArray) -> Void)?) -> Void = {
                _, _, done in done?(NSArray())
            }
            class_replaceMethod(readerClass, pairs, imp_implementationWithBlock(empty), "v@:@@")
        }
        let olderPairs = NSSelectorFromString("contactsNamePhoneticPairsFromInputMode:")
        if class_getInstanceMethod(readerClass, olderPairs) != nil {
            let empty: @convention(block) (AnyObject, AnyObject?) -> NSArray = { _, _ in NSArray() }
            class_replaceMethod(readerClass, olderPairs, imp_implementationWithBlock(empty), "@@:@")
        }
        lastProblem = "此版本 macOS 通訊錄介面不相容"
        report("通訊錄：\(lastProblem!)")
    }

    private static let lock = NSLock()
    private static var installed = false
    private static var lastProblem: String?
    private static var reporter: ((String) -> Void)?
    private static let store = Store()

    private final class Store: NSObject {
        @objc(enumerateContactsWithFetchRequest:error:usingBlock:)
        func enumerateContacts(with request: AnyObject?, error: UnsafeMutablePointer<NSError?>?,
                               usingBlock block: (CNContact, UnsafeMutablePointer<ObjCBool>) -> Void) -> Bool {
            let (people, problem) = readPeople()
            AddressBookFile.lock.lock()
            AddressBookFile.lastProblem = problem
            let report = AddressBookFile.reporter
            AddressBookFile.lock.unlock()
            if let problem {
                report?("通訊錄：\(problem)")
            }
            var stop: ObjCBool = false
            for person in people {
                let contact = CNMutableContact()
                contact.familyName = person.family
                contact.givenName = person.given
                contact.phoneticFamilyName = person.phoneticFamily
                contact.phoneticGivenName = person.phoneticGiven
                block(contact, &stop)
                if stop.boolValue { break }
            }
            return true
        }
    }

    private struct Person: Hashable {
        var family = "", given = "", phoneticFamily = "", phoneticGiven = ""
    }

    private static let columns: [(column: String, field: WritableKeyPath<Person, String>)] = [
        ("ZLASTNAME", \.family), ("ZFIRSTNAME", \.given),
        ("ZPHONETICLASTNAME", \.phoneticFamily), ("ZPHONETICFIRSTNAME", \.phoneticGiven),
    ]

    private static func readPeople() -> (people: [Person], problem: String?) {
        // Contacts are optional: without Full Disk Access or the AddressBook folder picked in Settings, the folder
        // is never opened (no system question) and the engine simply has no contact names.
        guard SystemPermissions.contactsReadable() else { return ([], nil) }
        let base = (ZhuyinEngineBridge.realHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/AddressBook")
        let files: [String]
        switch databases(in: base) {
        case .failure(let problem): return ([], problem)
        case .success(let found): files = found
        }
        var people = Set<Person>()
        var problems: [String] = []
        for file in files {
            switch read(file) {
            case .success(let found): people.formUnion(found)
            case .failure(let problem): problems.append(problem)
            }
        }
        return (Array(people), problems.isEmpty ? nil : problems.joined(separator: "；"))
    }

    private enum Outcome<T> { case success(T), failure(String) }

    private static func databases(in base: String) -> Outcome<[String]> {
        let manager = FileManager.default
        var folders = [base]
        do {
            _ = try manager.contentsOfDirectory(atPath: base)
        } catch {
            if posixCode(error) == ENOENT { return .success([]) }
            return .failure("讀不到通訊錄的資料夾（\(describe(error))）")
        }
        let sources = (base as NSString).appendingPathComponent("Sources")
        if manager.fileExists(atPath: sources) {
            do {
                folders += try manager.contentsOfDirectory(atPath: sources).sorted()
                    .map { (sources as NSString).appendingPathComponent($0) }
            } catch {
                return .failure("讀不到通訊錄裡各個帳號的資料夾（\(describe(error))）")
            }
        }
        var files: [String] = []
        for folder in folders {
            var isFolder: ObjCBool = false
            guard manager.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else { continue }
            let names: [String]
            do { names = try manager.contentsOfDirectory(atPath: folder) } catch {
                return .failure("讀不到 \(shortPath(folder))（\(describe(error))）")
            }
            let newest = names.compactMap { name -> (Int, String)? in
                guard name.hasPrefix("AddressBook-v"), name.hasSuffix(".abcddb"),
                      let version = Int(name.dropFirst("AddressBook-v".count).dropLast(".abcddb".count)) else { return nil }
                return (version, name)
            }.max { $0.0 < $1.0 }
            if let newest { files.append((folder as NSString).appendingPathComponent(newest.1)) }
        }
        return .success(files)
    }

    private static func read(_ file: String) -> Outcome<Set<Person>> {
        let manager = FileManager.default
        let short = shortPath(file)
        let copyFolder = (NSTemporaryDirectory() as NSString).appendingPathComponent("zyfixer-addressbook-\(UUID().uuidString)")
        defer { try? manager.removeItem(atPath: copyFolder) }
        let copy = (copyFolder as NSString).appendingPathComponent((file as NSString).lastPathComponent)
        do {
            try manager.createDirectory(atPath: copyFolder, withIntermediateDirectories: true)
            try manager.copyItem(atPath: file, toPath: copy)
            for suffix in ["-wal", "-shm"] where manager.fileExists(atPath: file + suffix) {
                try manager.copyItem(atPath: file + suffix, toPath: copy + suffix)
            }
        } catch {
            return .failure("讀不到 \(short)（\(describe(error))）")
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(copy, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "?"
            sqlite3_close(db)
            return .failure("打不開 \(short)（\(message)）")
        }
        defer { sqlite3_close(db) }
        guard let table = tables(db).first(where: { Set(columnsOf($0, db)).isSuperset(of: ["ZFIRSTNAME", "ZLASTNAME"]) }) else {
            return .failure("\(short) 的格式我們認不得（找不到放姓和名的那一張表）")
        }
        let present = Set(columnsOf(table, db))
        let used = columns.filter { present.contains($0.column) }
        let select = "SELECT " + used.map { "\"\($0.column)\"" }.joined(separator: ", ") + " FROM \"\(table)\""
            + " WHERE coalesce(ZFIRSTNAME, '') <> '' OR coalesce(ZLASTNAME, '') <> ''"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, select, -1, &statement, nil) == SQLITE_OK else {
            return .failure("讀不了 \(short) 的名字（\(String(cString: sqlite3_errmsg(db)))）")
        }
        defer { sqlite3_finalize(statement) }
        var people = Set<Person>()
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            var person = Person()
            for (index, column) in used.enumerated() {
                if let text = sqlite3_column_text(statement, Int32(index)) {
                    person[keyPath: column.field] = String(cString: text)
                }
            }
            people.insert(person)
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else {
            return .failure("讀 \(short) 讀到一半出錯（\(String(cString: sqlite3_errmsg(db)))）")
        }
        return .success(people)
    }

    private static func tables(_ db: OpaquePointer) -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type = 'table'", -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var names: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) { names.append(String(cString: text)) }
        }
        return names
    }

    private static func columnsOf(_ table: String, _ db: OpaquePointer) -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\"\(table)\")", -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var names: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 1) { names.append(String(cString: text)) }
        }
        return names
    }

    private static func shortPath(_ path: String) -> String {
        path.replacingOccurrences(of: ZhuyinEngineBridge.realHomeDirectory(), with: "~")
    }

    private static func posixCode(_ error: Error) -> Int32? {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return Int32(ns.code) }
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError, under.domain == NSPOSIXErrorDomain { return Int32(under.code) }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError { return ENOENT }
        return nil
    }

    private static func describe(_ error: Error) -> String {
        let code = posixCode(error)
        if code == EPERM || code == EACCES || (error as NSError).code == NSFileReadNoPermissionError {
            return "系統不讓讀"
        }
        if let code { return String(cString: strerror(code)) }
        return (error as NSError).localizedDescription
    }
}
