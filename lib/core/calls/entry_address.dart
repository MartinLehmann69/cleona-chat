/// An address under which a node is reachable — host and port.
///
/// S438 (inventory W3 C2): moved here from `sync/entry_record.dart`, the
/// V4.1 entry store. That file had no other living part; its three users
/// are the call path (`address_candidates.dart`, `plane_d_call_transport.dart`,
/// `plane_d_host.dart`, §17.3), which hands a mapped address (port mapping,
/// §5.4) to the punch window as one candidate.
final class EntryAddress {
  final String host;
  final int port;
  const EntryAddress(this.host, this.port);

  bool get isV6 => host.contains(':');

  @override
  bool operator ==(Object other) =>
      other is EntryAddress && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(host, port);

  @override
  String toString() => isV6 ? '[$host]:$port' : '$host:$port';
}
