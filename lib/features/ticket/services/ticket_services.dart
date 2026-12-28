import 'package:mobo_event/features/ticket/model/ticket_prd.dart';

import '../../../core/services/odoo_session_manager.dart';
import '../../../core/utils/odoo_compat.dart';

/// The Odoo calls for tickets and their products.
class TicketServices {

  /// Fetch ticket products for an event
  Future fetchTicketProduct({String? search, int limit = 3}) async {
    try {
      final compat = await OdooCompat.current();

      final domain = [
        [compat.eventProductTrackingField, '=', 'event'],
      ];
      if (search != null && search.isNotEmpty) {
        domain.add(['name', 'ilike', search]);
      }

      final response = await OdooSessionManager.callKwWithCompany({
        'model': 'product.product',
        'method': 'search_read',
        'args': [],
        // Only what TicketPrdModel reads. Every field would also pull product
        // relations (suppliers, stock…) an event user may not be allowed to
        // read, failing the whole search.
        'kwargs': {
          'domain': domain,
          'limit': limit,
          'fields': ['name', 'list_price', 'type'],
        },
      });

      final res = response as List;
      final eventProduct = res
          .map((single) => TicketPrdModel.fromOdoo(single))
          .toList();
      return eventProduct;
    } catch (e) {
      rethrow;
    }
  }

  /// Edit a ticket for an event
  Future editTicket({
    required int ticketId,
    required int eventId,
    required Map<String, dynamic> payload,
  }) async {
    try {
      await OdooSessionManager.callKwWithCompany({
        'model': 'event.event',
        'method': 'write',
        'args': [
          [eventId],
          {
            'event_ticket_ids': [
              [1, ticketId, payload],
            ],
          },
        ],
        'kwargs': {},
      });
    } catch (e) {
      rethrow;
    }
  }

  /// Create a ticket for an event
  Future<int> createTicket({
    required int eventId,
    int? productId,
    String? name,
    double? price,
    DateTime? saleStart,
    DateTime? saleEnd,
    int? seatsMax,
    int? seatsLimit,
  }) async {
    String formatOdooDateTime(DateTime dt) {
      final local = dt.toLocal();
      return "${local.year.toString().padLeft(4, '0')}-"
          "${local.month.toString().padLeft(2, '0')}-"
          "${local.day.toString().padLeft(2, '0')} "
          "${local.hour.toString().padLeft(2, '0')}:"
          "${local.minute.toString().padLeft(2, '0')}:"
          "${local.second.toString().padLeft(2, '0')}";
    }

    try {
      final Map<String, dynamic> data = {'event_id': eventId};

      if (productId != null) data['product_id'] = productId;
      if (name != null && name.isNotEmpty) data['name'] = name;
      if (price != null) data['price'] = price;

      if (saleStart != null) {
        data['start_sale_datetime'] = formatOdooDateTime(saleStart);
      }
      if (saleEnd != null) {
        data['end_sale_datetime'] = formatOdooDateTime(saleEnd);
      }

      if (seatsMax != null) data['seats_max'] = seatsMax;
      if (seatsLimit != null) data['limit_max_per_order'] = seatsLimit;

      final result = await OdooSessionManager.callKwWithCompany({
        'model': 'event.event.ticket',
        'method': 'create',
        'args': [data],
        'kwargs': {},
      });

      return result;
    } catch (e) {
      rethrow;
    }
  }
}
