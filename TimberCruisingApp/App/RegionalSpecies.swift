// Regional species presets — a "pick your
// region, get the right species pre-selected" onboarding pattern.
// Cuts first-run friction: the cruiser picks once and the rest of
// the app filters its species pickers to the relevant 8–15 species.
//
// Codes follow USDA FIA standard 4-letter species codes so downstream
// CSV / handoff into Forest-Management software lines up. The
// regional groupings cover the major US timber regions; non-US users
// pick "All species" or extend via Settings later.
//
// Storage: `AppSettings.region` is a UserDefaults string keyed off
// `Region.rawValue`. nil = first-run, the picker sheet has been
// neither shown nor dismissed; "all" = explicitly all-species mode.

import Foundation
import Models

public enum Region: String, CaseIterable, Identifiable, Sendable {
    case pnwWest    = "pnw_west"
    case pnwEast    = "pnw_east"
    case nRockies   = "n_rockies"
    case nSierra    = "n_sierra"
    case sSierra    = "s_sierra"
    case caCoast    = "ca_coast"
    case southwest  = "southwest"
    case coastalPlain = "coastal_plain"
    case piedmont   = "piedmont"
    case appalachian = "appalachian"
    case bottomland = "bottomland"
    case all        = "all"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .pnwWest:       return "PNW — West Side"
        case .pnwEast:       return "PNW — East Side"
        case .nRockies:      return "Northern Rockies"
        case .nSierra:       return "Northern Sierra"
        case .sSierra:       return "Southern Sierra"
        case .caCoast:       return "California Coast"
        case .southwest:     return "Southwest"
        case .coastalPlain:  return "Coastal Plain"
        case .piedmont:      return "Piedmont"
        case .appalachian:   return "Appalachian"
        case .bottomland:    return "Bottomland / Delta"
        case .all:           return "All species"
        }
    }

    public var subtitle: String {
        switch self {
        case .pnwWest:       return "Coastal OR/WA — DF, WH, RC, RA, GF"
        case .pnwEast:       return "Cascades east — PP, LP, GF, ES"
        case .nRockies:      return "ID, MT — DF, LP, ES, GF, AS"
        case .nSierra:       return "Northern CA Sierra — PP, RF, IC, DF"
        case .sSierra:       return "Southern Sierra — JP, RF, IC, GS"
        case .caCoast:       return "Coast Ranges — CR, DF, TO, MA"
        case .southwest:     return "AZ/NM/UT — PP, JU, PI, AS, ES"
        case .coastalPlain:  return "Southern coastal — LL, SP, LP, SG"
        case .piedmont:      return "Mid-South Atlantic — LP, SP, RO, WO"
        case .appalachian:   return "Appalachian — RO, WO, YP, RM, BL"
        case .bottomland:    return "Mississippi delta — BG, RG, GA, SY"
        case .all:           return "Show every species in the database"
        }
    }
}

/// Pre-loaded species for a region: (app storage code, common name).
/// Keep unambiguous short codes unchanged. The US-* IDs below are ForestiX
/// identifiers for different species that the old picker stored under one code.
public enum RegionalSpecies {

    private static let legacyAmbiguousCodes: Set<String> = ["BG", "BO", "LP", "SP", "WO"]
    private static let shortAliases: [String: String] = [
        "US-BG-BALDCYPRESS": "BG", "US-BG-BLACKGUM": "BG",
        "US-BO-BUR": "BO", "US-BO-CA-BLACK": "BO",
        "US-LP-LOBLOLLY": "LP", "US-LP-LODGEPOLE": "LP",
        "US-SP-SHORTLEAF": "SP", "US-SP-SLASH": "SP", "US-SP-SUGAR": "SP",
        "US-WO-WATER": "WO", "US-WO-WHITE": "WO"
    ]

    public static func isAmbiguousLegacyCode(_ code: String) -> Bool {
        legacyAmbiguousCodes.contains(code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
    }

    /// The suffix in a named picker option is a familiar field alias, not
    /// the identity that the picker writes or an official taxonomy code.
    public static func pickerCode(for storageCode: String) -> String {
        shortAliases[storageCode.uppercased()] ?? storageCode
    }

    public static func defaultSpecies(for region: Region) -> [(String, String)] {
        switch region {
        case .pnwWest:
            return [
                ("DF", "Douglas-fir"),
                ("WH", "Western hemlock"),
                ("RC", "Western redcedar"),
                ("SS", "Sitka spruce"),
                ("RA", "Red alder"),
                ("GF", "Grand fir"),
                ("BM", "Bigleaf maple"),
                ("WW", "Western white pine"),
                ("PSF", "Pacific silver fir"),
            ]
        case .pnwEast:
            return [
                ("PP", "Ponderosa pine"),
                ("US-LP-LODGEPOLE", "Lodgepole pine"),
                ("GF", "Grand fir"),
                ("ES", "Engelmann spruce"),
                ("DF", "Douglas-fir"),
                ("WL", "Western larch"),
                ("SAF", "Subalpine fir"),
            ]
        case .nRockies:
            return [
                ("DF", "Douglas-fir"),
                ("US-LP-LODGEPOLE", "Lodgepole pine"),
                ("PP", "Ponderosa pine"),
                ("ES", "Engelmann spruce"),
                ("SAF", "Subalpine fir"),
                ("GF", "Grand fir"),
                ("WL", "Western larch"),
                ("AS", "Aspen"),
            ]
        case .nSierra:
            return [
                ("PP", "Ponderosa pine"),
                ("RF", "Red fir"),
                ("IC", "Incense cedar"),
                ("WF", "White fir"),
                ("DF", "Douglas-fir"),
                ("US-SP-SUGAR", "Sugar pine"),
                ("US-BO-CA-BLACK", "California black oak"),
            ]
        case .sSierra:
            return [
                ("JP", "Jeffrey pine"),
                ("RF", "Red fir"),
                ("IC", "Incense cedar"),
                ("WF", "White fir"),
                ("GS", "Giant sequoia"),
                ("PP", "Ponderosa pine"),
                ("US-SP-SUGAR", "Sugar pine"),
            ]
        case .caCoast:
            return [
                ("CR", "Coast redwood"),
                ("DF", "Douglas-fir"),
                ("TO", "Tanoak"),
                ("MA", "Pacific madrone"),
                ("US-BO-CA-BLACK", "California black oak"),
                ("LO", "Live oak"),
            ]
        case .southwest:
            return [
                ("PP", "Ponderosa pine"),
                ("JU", "Juniper"),
                ("PI", "Piñon pine"),
                ("AS", "Aspen"),
                ("ES", "Engelmann spruce"),
                ("SAF", "Subalpine fir"),
                ("DF", "Douglas-fir"),
            ]
        case .coastalPlain:
            return [
                ("LL", "Longleaf pine"),
                ("US-SP-SLASH", "Slash pine"),
                ("US-LP-LOBLOLLY", "Loblolly pine"),
                ("SG", "Sweetgum"),
                ("US-BG-BLACKGUM", "Blackgum"),
                ("RB", "River birch"),
                ("US-WO-WATER", "Water oak"),
            ]
        case .piedmont:
            return [
                ("US-LP-LOBLOLLY", "Loblolly pine"),
                ("US-SP-SHORTLEAF", "Shortleaf pine"),
                ("VP", "Virginia pine"),
                ("RO", "Red oak"),
                ("US-WO-WHITE", "White oak"),
                ("YP", "Yellow-poplar"),
                ("HI", "Hickory"),
                ("SG", "Sweetgum"),
            ]
        case .appalachian:
            return [
                ("RO", "Red oak"),
                ("US-WO-WHITE", "White oak"),
                ("YP", "Yellow-poplar"),
                ("RM", "Red maple"),
                ("SM", "Sugar maple"),
                ("BL", "Black locust"),
                ("BC", "Black cherry"),
                ("HI", "Hickory"),
                ("WP", "Eastern white pine"),
            ]
        case .bottomland:
            return [
                ("US-BG-BALDCYPRESS", "Baldcypress"),
                ("RG", "Red gum"),
                ("GA", "Green ash"),
                ("SY", "Sycamore"),
                ("OK", "Overcup oak"),
                ("US-BO-BUR", "Bur oak"),
                ("CO", "Cherrybark oak"),
            ]
        case .all:
            return []   // empty = no filter applied
        }
    }

    /// Resolves a stored code to its human-readable common name,
    /// searching across every region's preset list so a code tallied in
    /// one region still reads correctly anywhere it's displayed. This is
    /// display-only: stored `speciesCode` values and CSV columns keep the
    /// code. Free-typed or otherwise unknown codes (not in any region,
    /// e.g. "OT") fall back to the raw code so nothing is hidden. Old
    /// ambiguous codes have no recorded region/name, so never infer one.
    public static func name(forCode code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return code }
        if isAmbiguousLegacyCode(trimmed) { return "\(trimmed.uppercased()) (legacy code)" }
        return SpeciesNameLookup.shared.record(trimmed)?.commonName ?? canonicalNames[trimmed.uppercased()] ?? code
    }

    /// Code → common name, built once from all regional presets. First
    /// occurrence wins across identical entries for the same species.
    private static let canonicalNames: [String: String] = {
        var map: [String: String] = [:]
        for region in Region.allCases {
            for (code, name) in defaultSpecies(for: region) {
                let key = code.uppercased()
                if map[key] == nil { map[key] = name }
            }
        }
        // Fold in the non-US country presets (Finland / Germany / Korea) so a
        // code tallied under a metric country still reads correctly wherever
        // it's displayed.
        for (code, name) in Country.allNonUSSpecies {
            let key = code.uppercased()
            if map[key] == nil { map[key] = name }
        }
        return map
    }()
}
