// Ed25519 helper for Clacktile's self-updater (CryptoKit, no dependencies).
//
//   swift scripts/sign-update.swift generate          < /dev/null  > private.b64
//   swift scripts/sign-update.swift public            < private.b64
//   swift scripts/sign-update.swift sign <file>       < private.b64
//   swift scripts/sign-update.swift verify <file> <signature-b64> <public-b64>
//   swift scripts/sign-update.swift appcast <zip> <out.json> --version V --build N \
//         --url U --public-key K [--min-system 13.0] [--notes T]   < private.b64
//
// The private key is ALWAYS read from standard input (base64 of the 32-byte
// raw representation), never from the command line, so it does not show up
// in `ps` or shell history. scripts/release.sh pipes it straight from the
// login keychain:
//
//   security find-generic-password -s dev.clacktile.update-signing \
//       -a ed25519-private -w | swift scripts/sign-update.swift sign build/Clacktile-1.0.1.zip
//
// `generate` prints a NEW private key to stdout; only ever pipe it into the
// keychain (scripts/generate-update-key.sh does that), never to a terminal.
//
// Exit status: 0 ok, 1 failure (bad key, unreadable file, bad signature), 64 usage.

import CryptoKit
import Foundation

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data(("sign-update: " + message + "\n").utf8))
    exit(code)
}

func readPrivateKey() -> Curve25519.Signing.PrivateKey {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    guard let text = String(data: input, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
          !text.isEmpty else {
        fail("expected the base64 private key on standard input")
    }
    guard let raw = Data(base64Encoded: text), raw.count == 32 else {
        fail("standard input is not a base64 32-byte Ed25519 private key")
    }
    do {
        return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    } catch {
        fail("invalid private key: \(error)")
    }
}

func readFile(_ path: String) -> Data {
    do {
        // Mapped, so a large archive is not copied onto the heap.
        return try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
    } catch {
        fail("cannot read \(path): \(error.localizedDescription)")
    }
}

let args = Array(CommandLine.arguments.dropFirst())
let usage = """
    usage: sign-update.swift generate | public | sign <file> | verify <file> <sig-b64> <pub-b64>
           | appcast <zip> <out.json> --version V --build N --url U --public-key K [...]
    (private keys are read from standard input)
    """

guard let command = args.first else { fail(usage, code: 64) }

switch command {
case "generate":
    guard args.count == 1 else { fail(usage, code: 64) }
    let key = Curve25519.Signing.PrivateKey()
    print(key.rawRepresentation.base64EncodedString())

case "public":
    guard args.count == 1 else { fail(usage, code: 64) }
    print(readPrivateKey().publicKey.rawRepresentation.base64EncodedString())

case "sign":
    guard args.count == 2 else { fail(usage, code: 64) }
    let key = readPrivateKey()
    let data = readFile(args[1])
    let signature: Data
    do {
        signature = try key.signature(for: data)
    } catch {
        fail("signing failed: \(error)")
    }
    // Self-check before anything is published.
    guard key.publicKey.isValidSignature(signature, for: data) else {
        fail("signature did not verify against its own public key")
    }
    print(signature.base64EncodedString())

case "appcast":
    // appcast <zip> <out.json> --version V --build N --url U --public-key K
    //         [--min-system 13.0] [--notes TEXT] [--published-at ISO8601]
    // Signs <zip>, checks the signature against the public key the app was
    // built with (so a keychain key that does not match the app is caught
    // before anything is published) and writes the appcast JSON.
    var positional: [String] = []
    var opts: [String: String] = [:]
    var i = 1
    while i < args.count {
        let a = args[i]
        if a.hasPrefix("--") {
            guard i + 1 < args.count else { fail("\(a) needs a value", code: 64) }
            opts[String(a.dropFirst(2))] = args[i + 1]
            i += 2
        } else {
            positional.append(a)
            i += 1
        }
    }
    guard positional.count == 2, let version = opts["version"], let buildText = opts["build"],
          let build = Int(buildText), build > 0, let url = opts["url"], let expectedPub = opts["public-key"] else {
        fail("usage: appcast <zip> <out.json> --version V --build N --url U --public-key K [--min-system V] [--notes T] [--published-at T]", code: 64)
    }
    let key = readPrivateKey()
    let actualPub = key.publicKey.rawRepresentation.base64EncodedString()
    guard actualPub == expectedPub else {
        fail("the keychain key's public key (\(actualPub)) is not the one compiled into the app (\(expectedPub)); refusing to sign")
    }
    let data = readFile(positional[0])
    guard let signature = try? key.signature(for: data), key.publicKey.isValidSignature(signature, for: data) else {
        fail("signing failed")
    }
    let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let published = opts["published-at"] ?? ISO8601DateFormatter().string(from: Date())
    var feed: [String: Any] = [
        "version": version,
        "build": build,
        "minimumSystemVersion": opts["min-system"] ?? "13.0",
        "url": url,
        "length": data.count,
        "sha256": sha,
        "ed25519": signature.base64EncodedString(),
        "publishedAt": published,
    ]
    if let notes = opts["notes"], !notes.isEmpty { feed["notes"] = notes }
    do {
        let json = try JSONSerialization.data(withJSONObject: feed,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (json + Data("\n".utf8)).write(to: URL(fileURLWithPath: positional[1]))
    } catch {
        fail("cannot write \(positional[1]): \(error.localizedDescription)")
    }
    print("wrote \(positional[1]) (\(data.count) bytes signed, sha256 \(sha.prefix(12))…)")

case "verify":
    guard args.count == 4 else { fail(usage, code: 64) }
    let data = readFile(args[1])
    guard let sig = Data(base64Encoded: args[2]),
          let pubRaw = Data(base64Encoded: args[3]),
          let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: pubRaw) else {
        fail("bad signature or public key encoding")
    }
    guard pub.isValidSignature(sig, for: data) else { fail("signature INVALID") }
    print("signature ok")

default:
    fail(usage, code: 64)
}
