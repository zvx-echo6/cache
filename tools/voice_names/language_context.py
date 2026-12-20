"""Optional OSM-backed language fields from the North America feed."""

LANGUAGES = ("es", "fr")
FIELDS = ("language_flags", "language_by_country")


def metadata(item):
    return {field: item[field] for field in FIELDS if field in item}


def validate(item):
    def flags(values):
        return isinstance(values, list) and all(value in LANGUAGES for value in values)

    if "language_flags" in item and not flags(item["language_flags"]):
        raise ValueError("invalid voice-name language flags")
    if "language_by_country" in item:
        countries = item["language_by_country"]
        if not isinstance(countries, dict) or any(
            country not in ("US", "Canada", "Mexico") or not flags(values)
            for country, values in countries.items()
        ):
            raise ValueError("invalid voice-name country language flags")


def flags_for(item):
    return set(item.get("language_flags", ())).union(*item.get("language_by_country", {}).values())
