"""Compile production provider saves against a volatile, fault-injectable keychain."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
def swift(name):
    return (root / "Mocca" / f"{name}.swift").read_text()

storage = swift("SecureStore").split("enum ChatBubbleStyle:")[0]
for api in ("CopyMatching", "Update", "Add", "Delete"):
    storage = storage.replace(f"SecItem{api}(", f"fixtureSecItem{api}(")
assert " SecItem" not in storage
storage = storage.replace("UserDefaults.standard", "testDefaults")
app = swift("AppModel")
edits = (app[app.index("    func retryUnavailableProviderKeys("):app.index("    @discardableResult\n    func deleteModel(")]
         + app[app.index("    func deleteProviders("):app.index("    func selectModel(")])
adapter = r'''
let suite = "test.mocca.credentials." + UUID().uuidString
let testDefaults = UserDefaults(suiteName: suite)!
defer { testDefaults.removePersistentDomain(forName: suite) }
var contents = [String:Data]()
var operations = [String]()
var failAt = Set<Int>()
func account(_ request: CFDictionary, _ action: String) -> String? {
    let fields = request as! [String:Any]
    precondition(fields[kSecAttrService as String] as? String == "com.uuzsama450.mocca.providers")
    operations.append(action)
    if failAt.contains(operations.count) { return nil }
    return fields[kSecAttrAccount as String] as? String
}
func fixtureSecItemCopyMatching(_ q: CFDictionary, _ out: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    guard let id = account(q, "read") else { return errSecInteractionNotAllowed }
    guard let item = contents[id] else { return errSecItemNotFound }
    out?.pointee = item as CFData
    return errSecSuccess
}
func fixtureSecItemAdd(_ q: CFDictionary, _ out: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    guard let id = account(q, "add") else { return errSecAuthFailed }
    guard contents[id] == nil else { return errSecDuplicateItem }
    let fields = q as! [String:Any]
    precondition(fields[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    contents[id] = fields[kSecValueData as String] as? Data
    return errSecSuccess
}
func fixtureSecItemUpdate(_ q: CFDictionary, _ fields: CFDictionary) -> OSStatus {
    guard let id = account(q, "update") else { return errSecAuthFailed }
    guard contents[id] != nil else { return errSecItemNotFound }
    contents[id] = (fields as! [String:Any])[kSecValueData as String] as? Data
    return errSecSuccess
}
func fixtureSecItemDelete(_ q: CFDictionary) -> OSStatus {
    guard let id = account(q, "delete") else { return errSecAuthFailed }
    return contents.removeValue(forKey:id) == nil ? errSecItemNotFound : errSecSuccess
}

enum AssistantMediaStore {
    static var removed = 0
    static func remove(_ reference: String?) { removed += 1 }
}
final class Model {
    var providers: [ProviderConfiguration]
    var unavailableProviderIDs: Set<UUID>
    var favoriteProviderIDs: Set<UUID> = []
    var selectedModel: ModelSelection?
    init() { (providers, unavailableProviderIDs) = ProviderPersistence.loadProviders() }
    func repairSelection() {}
    func repairOCRSelection() {}
    func repairDedicatedModelSelections() {}
    func selectModel(providerID: UUID, modelID: String) {}
'''
tests = r'''
}
var cases = 0
func check(_ ok: Bool, _ label: String) {
    if !ok { fatalError("FAILED " + label) }
    cases += 1
}
func reset(_ fault: Int...){ operations.removeAll(); failAt = Set(fault) }
let model = Model()
let idx = 0
var old = model.providers[idx]
let id = old.id.uuidString
let multi = id + ".multi-keys"
old.apiKey = "test-main"
old.apiKeys = [ProviderAPIKey(name:"A",key:"test-array")]
model.favoriteProviderIDs.insert(old.id)
check(model.upsertProvider(old), "seed")
check(Model().providers[idx] == old, "read back both")
let snapshot = contents
let defaults = testDefaults.data(forKey:"providers_v1")!
check(!String(decoding:defaults,as:UTF8.self).contains("test-"), "no secrets in defaults")
func expectFailure(_ label:String, _ action:()->Bool){
    check(!action(), label)
    check(contents == snapshot, label+" previous bytes")
    check(testDefaults.data(forKey:"providers_v1") == defaults, label+" previous defaults")
    check(model.providers[idx] == old, label+" previous model")
}
var both = old
both.apiKey = "test-updated"
both.apiKeys[0].key = "test-array-updated"
var new = both
new.id = UUID()
for n in 1...4 {
    reset(n)
    expectFailure("update step \(n)") { model.upsertProvider(both) }
    reset(n)
    expectFailure("insert step \(n)") { model.upsertProvider(new) }
    reset(n)
    expectFailure("remove step \(n)") { model.deleteProviders(at:IndexSet(integer:idx)) }
    check(model.favoriteProviderIDs.contains(old.id) && AssistantMediaStore.removed == 0, "no early media removal")
}
reset(2)
expectFailure("secondary read") { model.upsertProvider(both) }
check(operations == ["read","read"], "no write before reading pair")
reset(4,5)
check(!model.upsertProvider(both) && model.unavailableProviderIDs == [old.id], "undo failure blocks stale edit")
check(!model.upsertProvider(old), "blocked after double failure")
reset()
model.retryUnavailableProviderKeys()
check(model.providers[idx].apiKey == both.apiKey && model.providers[idx].apiKeys == old.apiKeys,
      "recover actual pair after failed undo")
check(model.upsertProvider(old), "repair after denied undo")
let repairedDefaults = testDefaults.data(forKey:"providers_v1")
check(try! JSONDecoder().decode([ProviderConfiguration].self, from:repairedDefaults!) ==
      JSONDecoder().decode([ProviderConfiguration].self, from:defaults), "repair previous flags")
testDefaults.set(defaults,forKey:"providers_v1")
var clear = old
clear.apiKey = ""
reset(2)
expectFailure("explicit clear") { model.upsertProvider(clear) }
clear.apiKeys = []
reset(4)
expectFailure("clear rollback") { model.upsertProvider(clear) }
for n in 1...2 {
    reset(n)
    let locked = Model()
    check(locked.unavailableProviderIDs == [old.id], "unavailable is not absent")
    reset()
    check(!locked.upsertProvider(locked.providers[idx]), "no blank save")
    check(!locked.deleteProviders(at:IndexSet(integer:idx)), "do not remove unavailable")
    check(!locked.restoreDefaultProviders(), "skip seeding on failed load")
    check(locked.setProviderEnabled(!old.enabled,id:old.id), "metadata still writable")
    check(operations.isEmpty && contents == snapshot,"no destructive retry")
    locked.retryUnavailableProviderKeys()
    check(operations.count == 2 && locked.providers[idx].apiKey == old.apiKey &&
          locked.providers[idx].apiKeys == old.apiKeys && locked.unavailableProviderIDs.isEmpty, "targeted unlock retry")
    reset()
    locked.retryUnavailableProviderKeys()
    check(operations.isEmpty,"no repeat")
    check(locked.setProviderEnabled(old.enabled,id:old.id), "restore toggle")
}
for account in [id,multi] {
    contents[account] = Data([0xff])
    check(Model().unavailableProviderIDs.contains(old.id), "malformed value")
    contents = snapshot
}
reset()
check(model.upsertProvider(old) && operations.isEmpty,"unchanged")
reset()
var main = old
main.apiKey = "test-main2"
check(model.upsertProvider(main) && operations == ["read","update"],"one changed key")
reset()
main.apiKeys[0].key = "test-array2"
check(model.upsertProvider(main) && operations == ["read","update"],"only changed multi")
reset()
check(model.upsertProvider(clear) && contents[id] == nil,"clear main")
check(Model().providers[idx] == clear,"cleared pair after restart")
reset()
check(model.deleteProviders(at:IndexSet(integer:idx)) && contents[multi] == nil,"delete remaining")
check(model.restoreDefaultProviders() && Model().providers[idx].apiKey.isEmpty, "restore preset")
reset()
check(ProviderPersistence.saveProviders([old]) && Model().providers == [old], "backup save mode")
print("PASS",cases,"provider checks, including all single-failure positions in two-key saves and removal")
'''
source = "\n".join([swift("OpenAIRequestPolicy").split("enum AssistantImageGenerationSource")[0],
                    swift("ProviderModels"), storage, adapter, edits, tests])
with tempfile.TemporaryDirectory(prefix="mocca-provider-store-") as tmp:
    path = Path(tmp) / "main.swift"
    path.write_text(source)
    exe = path.with_suffix("")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", str(path), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
