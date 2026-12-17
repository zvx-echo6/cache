/// Build-time gate for internal acceptance controls. Normal builds remove
/// every call site guarded by this constant.
const internalAcceptanceEnabled = bool.fromEnvironment(
  'CACHE_INTERNAL_ACCEPTANCE',
  defaultValue: false,
);
