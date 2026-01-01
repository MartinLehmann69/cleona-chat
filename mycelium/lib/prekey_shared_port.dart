/// Where the shared stock of one-time prekeys (`prekey_shared_stock.dart`)
/// keeps its entries, and the formats a device names in its Type 15 (V4.2
/// §14.7 Type 15, §14.3 "Capability", §9.2 "Within 4.2").
library;

/// §14.7 Type 15 "the later formats the device reads, a bit each": the
/// display mark on the acknowledgement (§9.2, §21.5.5).
const int kStockReadsDisplayMark = 1;

/// What this build reads. A Type 15 of 4.2.10 names nothing.
const int kStockReads = kStockReadsDisplayMark;

/// Where the entries of the shared stock are kept — the application's store
/// (area of its own), or [PrekeySharedMemory].
abstract interface class PrekeySharedPort {
  Map<String, String> entries();
  void put(String key, String value);
  void remove(String key);
}

/// The entries in memory — for the smokes of this package.
class PrekeySharedMemory implements PrekeySharedPort {
  final Map<String, String> kept = {};
  @override
  Map<String, String> entries() => Map.of(kept);
  @override
  void put(String key, String value) => kept[key] = value;
  @override
  void remove(String key) => kept.remove(key);
}
