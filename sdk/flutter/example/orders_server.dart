// The parts desk: reserve parts from a van's stock. Prints the contact code a
// client needs, then serves until interrupted. Run against a built libhop:
//   HOP_LIBDIR=../../target/release dart run example/orders_server.dart
// ignore_for_file: avoid_print
import 'dart:io';

import 'package:hop_endpoint/hop_endpoint.dart';

Future<void> main() async {
  final stock = {'belt-a42': 5};
  // Order id -> receipt, so a repeated order is not reserved twice.
  final placed = <String, Map<String, Object>>{};
  final server = HopEndpoint();

  server.on('parts/orders', (req) {
    final {'id': String id, 'part': String part, 'qty': int qty} =
        req.json as Map<String, dynamic>;
    if (!placed.containsKey(id)) {
      final left = stock[part] ?? 0;
      if (qty > left) {
        return HopResponse.json(409, {'error': 'only $left left'});
      }
      stock[part] = left - qty;
      placed[id] = {'part': part, 'qty': qty, 'left': left - qty};
    }
    return HopResponse.json(201, placed[id]);
  });

  await listen(server, int.parse(Platform.environment['PORT'] ?? '9944'));
  print('contact code: ${server.contactCode}');
}
