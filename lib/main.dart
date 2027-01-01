  return available.isEmpty ? 'امکانات ثبت نشده' : available.join(' | ');
}

String mergeFileAddress(dynamic address, dynamic legacyDetails) {
  final main = (address ?? '').toString().trim();
  final details = (legacyDetails ?? '').toString().trim();
  if (details.isEmpty) return main;
  if (main.isEmpty) return details;
  if (_normalizeAreaName(main).contains(_normalizeAreaName(details))) return main;
  return '$main، $details';
}

int clientBudgetDifference(Map<String, dynamic> client, Map<String, dynamic> file) {
  final budget = money(client['budget']);
  final totalPrice = money(file['price']);
  // Use JavaScript's largest exactly representable integer as the no-match sentinel.
  if (budget <= 0 || totalPrice <= 0) return 0x1fffffffffffff;
  return (totalPrice - budget).abs();
}

bool matchesClientBudgetRecords(Map<String, dynamic> client, Map<String, dynamic> file) {
  final budget = money(client['budget']);
  final totalPrice = money(file['price']);
  if (budget <= 0 || totalPrice <= 0) return false;
  return (totalPrice - budget).abs() <= clientBudgetMatchRangeToman;
}

class MainPage extends StatefulWidget {
