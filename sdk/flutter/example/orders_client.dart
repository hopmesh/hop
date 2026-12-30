// Reserve parts from a running orders_server.dart. Run against a built libhop:
//   HOP_LIBDIR=../../target/release dart run example/orders_client.dart <contact code> [host] [port]
// ignore_for_file: avoid_print
import 'dart:io';

import 'package:hop_endpoint/hop_endpoint.dart';

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    print('usage: orders_client.dart <contact code> [host] [port]');
    exit(2);
  }
  final code = args[0];
  final host = args.length > 1 ? args[1] : 'localhost';
  final port = args.length > 2 ? int.parse(args[2]) : 9944;

  final client = HopEndpoint();
  await dial(client, host, port);
  for (final (id, qty) in [('van-7-1', 2), ('van-7-2', 4)]) {
    final res = await client.request(code, 'parts/orders', 'reserve',
        args: {'id': id, 'part': 'belt-a42', 'qty': qty});
    final answer = res.json as Map<String, dynamic>;
    final line = answer['error'] ??
        'reserved ${answer['qty']} x ${answer['part']}, ${answer['left']} left';
    print('${res.status} $line');
  }
  client.close();
}
