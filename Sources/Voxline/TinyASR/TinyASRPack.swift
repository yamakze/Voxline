import Foundation

/// Pinned compressed digests. One model can serve more than one explicit language.
public struct TinyASRPack: Identifiable, Sendable {
    public let id: String
    public let languages: [String]
    public let bytes: Int
    let digest: String

    public static let revision = "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239"
    static let vad = TinyASRPack(id: "silero_vad.onnx", languages: [], bytes: 1936861, digest: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13")
    public static let all: [TinyASRPack] = [
        .init(id: "en-ru-uk.tzf", languages: ["en", "ru", "uk"], bytes: 33400935, digest: "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53"),
        .init(id: "en-es-it-pt.tzf", languages: ["es", "it", "pt"], bytes: 32201841, digest: "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20"),
        .init(id: "uz.tzf", languages: ["uz-Latn", "uz-Cyrl"], bytes: 34192838, digest: "28593eb4d94907077162a508c3953913e25ee1ae7e1c49888812e86e4a955546"),
        .init(id: "fa.tzf", languages: ["fa"], bytes: 35815690, digest: "88dce8f9af55e337f325834222808017fe5764a35e5a8ac52375b4779808e71f"),
        .init(id: "en-km.tzf", languages: ["km"], bytes: 30127841, digest: "3c967ecf85208ef859f8610084df306b844f01a82f072aeda1413f960774d590"),
        .init(id: "ar.tzf", languages: ["ar"], bytes: 31288180, digest: "ab77dcb6a17fd2b4b0d0ecf1534f6b1147ab28dbabcd6e5a4c4340bdd5eeb4e3"),
        .init(id: "id-ms.tzf", languages: ["id", "ms"], bytes: 31307736, digest: "5f4dc3a9a59b4ffbac3dfcef3cbd487c1859cb3967f38c1400e7a85230ae7eac"),
        .init(id: "fr-de.tzf", languages: ["fr", "de"], bytes: 32274593, digest: "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226"),
        .init(id: "zh.tzf", languages: ["zh-Hans", "zh-Hant"], bytes: 37248428, digest: "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59"),
        .init(id: "tr-az.tzf", languages: ["tr", "az"], bytes: 31313496, digest: "8c24de3262e4615cb0734a32be7ebf9e48eaddf60d9a9bfd4f95d16bb0691a78"),
        .init(id: "hi-mr-ur.tzf", languages: ["hi", "mr", "ur"], bytes: 31845582, digest: "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed"),
        .init(id: "pl-cs-sk.tzf", languages: ["pl", "cs", "sk"], bytes: 31813763, digest: "66ecf9a7b787e9dc77e8b1eb56357e38f309101ea8c531825b34961f8da891fd"),
        .init(id: "bg-sr-hr-bs-sl-mk.tzf", languages: ["bg", "sr", "hr", "bs", "sl", "mk"], bytes: 36792910, digest: "5a0818f88129b4ca15a6e5684901329a056661d9b8b8025d69ac8bb242d9d189"),
        .init(id: "ko.tzf", languages: ["ko"], bytes: 37771646, digest: "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0"),
        .init(id: "vi.tzf", languages: ["vi"], bytes: 36794068, digest: "57435cb0ccc03aabd571b15fe550dcb5474f7abc75d4e7f541aaa7d5cf6d25fe"),
        .init(id: "nl-sv-no-da-is-af.tzf", languages: ["nl", "sv", "no-Bokmål", "no-Nynorsk", "da", "is", "af"], bytes: 38278216, digest: "f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234"),
        .init(id: "ja.tzf", languages: ["ja"], bytes: 38764152, digest: "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7"),
        .init(id: "he.tzf", languages: ["he"], bytes: 37799563, digest: "dcda824d137c690816796803af6dfccaab82beb3a1d9387e446803b12aa2d365"),
        .init(id: "kk-ky.tzf", languages: ["kk", "ky"], bytes: 37766858, digest: "9af0bc3bb49824d7c5e02a9f81118b19d5d8984af75479a8ab18e8e0ccc7bd12"),
        .init(id: "th-lo.tzf", languages: ["th", "lo"], bytes: 36804870, digest: "0293cfe94a3a344c308365e348570427d6436f7bcc737da961d69eedc4c2b7d8"),
        .init(id: "my.tzf", languages: ["my"], bytes: 35838550, digest: "d0deec7b8c745e5f66424c3b98e745d300b0c5f881372a040216dfcbdffda7ce"),
        .init(id: "gu-bn-pa-si-or-as.tzf", languages: ["gu", "bn", "pa", "si", "or", "as"], bytes: 38290793, digest: "5199fb8981ed019731d7baa1b078043607814b9c10ee76f0ef741a4583d9c83d"),
        .init(id: "ta-te-kn-ml.tzf", languages: ["ta", "te", "kn", "ml"], bytes: 38749394, digest: "650a602c38c3472f0edc7aed79419fa059dc1b8887dc2e49e2333503add04853"),
        .init(id: "hu-fi-et.tzf", languages: ["hu", "fi", "et"], bytes: 37774766, digest: "1a9748a89206e1dd0d34111d36e9c26e6ce81118da9258287601adcaaebca353"),
        .init(id: "ro-sq.tzf", languages: ["ro", "sq"], bytes: 36809390, digest: "3ded1e7a2330cf38ebabbf1521d90f91ab6f3c32fbf01be009910fc190546d91"),
        .init(id: "el.tzf", languages: ["el"], bytes: 35845004, digest: "d3f8672c1908d2bcc34c92ee33b32ea89deea0c0e94559b923d5b4a7f3cc2361"),
        .init(id: "ka-hy.tzf", languages: ["ka", "hy"], bytes: 36813389, digest: "28977ea8f4dae34968e1bc8f717dc8c34773fdbad97e5991c4fa369e22e5d73b"),
        .init(id: "yue.tzf", languages: ["yue"], bytes: 39728127, digest: "8e7cce5aed5c546930259bb7f0eb5073b72194c2a403775b5b30e00c32fec29e"),
        .init(id: "lt-lv.tzf", languages: ["lt", "lv"], bytes: 36807639, digest: "908d833e27a77289c20ff114b9567e45836d33eb7b79af037df649906b7d6991"),
        .init(id: "ku.tzf", languages: ["ku-Kurmanji", "ku-Sorani"], bytes: 36787158, digest: "142e1985f19571e75761fecd7d40d27d67f6c21090e4245cdebbb28205b08ae8"),
        .init(id: "tt-ba.tzf", languages: ["tt", "ba"], bytes: 37754681, digest: "3417ec872ce7cd9fff0935534a01d788d05b66d5c3e1b6c84f2b46d020442052"),
        .init(id: "mn.tzf", languages: ["mn"], bytes: 36715471, digest: "4ad0c074a4996f2e7de27a96504b5967fb53dc218b1c701c7c7b34d87f50f295"),
        .init(id: "tg.tzf", languages: ["tg"], bytes: 36742394, digest: "362f72d70df36b7c7dfeb78b440165d2c3035468dcb39eed0997aa371ebe2f69"),
        .init(id: "tk.tzf", languages: ["tk"], bytes: 36778359, digest: "17c8a03f92f6a80f3d20536fea81b685b8fe801f7b2226c767cf0f27fb27c967"),
        .init(id: "am.tzf", languages: ["am"], bytes: 36730123, digest: "51a75b6df8bdc1b1d220015c5a9849499dfe63b8e1c59b7e9d4fa5777f6bb827"),
        .init(id: "be.tzf", languages: ["be"], bytes: 36771925, digest: "550c75a2e67f7d9a8f9a294a30d174ea3d4e6823035ce7905581f034c406f744"),
    ]

    public static let allLanguages: [String] = all.flatMap(\.languages)
    static let knownAssetIDs: Set<String> = Set([vad.id] + all.map(\.id))

    public static func pack(for language: String) -> TinyASRPack? {
        all.first { $0.languages.contains(language) }
    }
}
