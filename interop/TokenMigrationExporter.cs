using System;
using System.Buffers.Binary;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.Json;

// One-shot exporter. Only the linked token is read, after authenticating the Mac.
public static class TokenMigrationExporter
{
    public static string Stage { get; private set; } = "VALIDATING_USER";

    public static void Run(string invitationPath)
    {
        using var invitation = JsonDocument.Parse(File.ReadAllBytes(invitationPath));
        var config = invitation.RootElement;
        if (WindowsIdentity.GetCurrent().User?.Value != config.GetProperty("expectedUserSid").GetString()
            || Process.GetCurrentProcess().SessionId != config.GetProperty("expectedSessionId").GetInt32())
            throw new InvalidOperationException();
        var id = config.GetProperty("id").GetString();
        if (!Guid.TryParse(id, out _) || config.GetProperty("host").GetString() != "192.0.2.50")
            throw new InvalidOperationException();
        byte[] context = Encoding.UTF8.GetBytes("bastion-token-migration-v1:" + id);
        byte[] macKey = Convert.FromBase64String(config.GetProperty("publicKey").GetString());
        using var ephemeral = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        using var peer = ImportKey(macKey);
        byte[] shared = ephemeral.DeriveRawSecretAgreement(peer.PublicKey);
        byte[] material = HKDF.DeriveKey(HashAlgorithmName.SHA256, shared, 64, new byte[32], context);
        CryptographicOperations.ZeroMemory(shared);
        byte[] aesKey = material.AsSpan(0, 32).ToArray();
        byte[] proofKey = material.AsSpan(32, 32).ToArray();
        CryptographicOperations.ZeroMemory(material);
        byte[] payload = null;
        try
        {
            Stage = "CONNECTING";
            using var socket = new TcpClient();
            socket.ConnectAsync("192.0.2.50", config.GetProperty("port").GetInt32()).WaitAsync(TimeSpan.FromSeconds(8)).GetAwaiter().GetResult();
            socket.ReceiveTimeout = 20000;
            socket.SendTimeout = 20000;
            using var stream = socket.GetStream();
            var hello = JsonSerializer.SerializeToUtf8Bytes(new { id, publicKey = Convert.ToBase64String(ExportKey(ephemeral)) });
            WriteFrame(stream, hello);
            Stage = "VERIFYING_RECEIVER";
            byte[] expected = HMACSHA256.HashData(proofKey, Encoding.UTF8.GetBytes("server-proof|").Concat(context).ToArray());
            byte[] actual = new byte[32];
            stream.ReadExactly(actual);
            if (!CryptographicOperations.FixedTimeEquals(actual, expected)) throw new CryptographicException();

            // DPAPI is never invoked until the receiver proves possession of its pinned key.
            Stage = "READING_LINKED_TOKEN";
            payload = ReadLinkedToken();
            byte[] nonce = RandomNumberGenerator.GetBytes(12);
            byte[] sealedBox = new byte[12 + payload.Length + 16];
            nonce.CopyTo(sealedBox, 0);
            using (var aes = new AesGcm(aesKey, 16))
                aes.Encrypt(nonce, payload, sealedBox.AsSpan(12, payload.Length), sealedBox.AsSpan(12 + payload.Length, 16), context);
            WriteFrame(stream, sealedBox);
            Stage = "WAITING_FOR_KEYCHAIN_ACK";
            if (stream.ReadByte() != 1) throw new InvalidOperationException();
        }
        finally
        {
            if (payload != null) CryptographicOperations.ZeroMemory(payload);
            CryptographicOperations.ZeroMemory(aesKey);
            CryptographicOperations.ZeroMemory(proofKey);
        }
    }

    private static byte[] ReadLinkedToken()
    {
        string directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "BastionGuard");
        Stage = "UNPROTECTING_LOGIN_REFERENCE";
        byte[] login = Unprotect(Path.Combine(directory, "portal-login.dpapi"), "BastionGuard.PortalLogin/v2");
        byte[] tokens = null;
        try
        {
            using var profile = JsonDocument.Parse(login);
            Stage = "SELECTING_LINKED_TOKEN";
            var root = profile.RootElement;
            if (root.GetProperty("Version").GetInt32() is not (2 or 3)) throw new InvalidOperationException();
            Guid linked = root.GetProperty("TotpTokenId").GetGuid();
            string username = root.GetProperty("Username").GetString();
            if (string.IsNullOrEmpty(username) || username.Length > 256) throw new InvalidOperationException();
            Stage = "UNPROTECTING_TOKEN_LIBRARY";
            tokens = Unprotect(Path.Combine(directory, "totp-tokens.dpapi"), "BastionGuard.TotpTokens/v1");
            using var library = JsonDocument.Parse(tokens);
            if (library.RootElement.GetProperty("Version").GetInt32() != 1) throw new InvalidOperationException();
            var matching = library.RootElement.GetProperty("Tokens").EnumerateArray()
                .Where(t => t.GetProperty("Id").GetGuid() == linked).ToArray();
            if (matching.Length != 1) throw new InvalidOperationException();
            var token = matching[0];
            Stage = "ENCODING_TOKEN_PROOF";
            string secret = token.GetProperty("SecretBase32").GetString();
            string algorithm = token.GetProperty("Algorithm").GetInt32() switch
            {
                0 => "SHA1", 1 => "SHA256", 2 => "SHA512", _ => throw new InvalidOperationException()
            };
            int digits = token.GetProperty("Digits").GetInt32();
            int period = token.GetProperty("PeriodSeconds").GetInt32();
            if (digits < 6 || digits > 8 || period < 15 || period > 120) throw new InvalidOperationException();
            Stage = "COMPUTING_TOTP";
            long proofTime = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            string proofCode = ComputeCode(secret, algorithm, digits, period, proofTime);
            return JsonSerializer.SerializeToUtf8Bytes(new { username, secret, algorithm, digits, period, proofTime, proofCode });
        }
        finally
        {
            CryptographicOperations.ZeroMemory(login);
            if (tokens != null) CryptographicOperations.ZeroMemory(tokens);
        }
    }

    private static byte[] Unprotect(string path, string purpose)
    {
        var info = new FileInfo(path);
        if (!info.Exists || info.Length <= 0 || info.Length > 1048576) throw new InvalidOperationException();
        return ProtectedData.Unprotect(File.ReadAllBytes(path), SHA256.HashData(Encoding.UTF8.GetBytes(purpose)), DataProtectionScope.CurrentUser);
    }

    private static string ComputeCode(string secret, string algorithm, int digits, int period, long time)
    {
        byte[] key = DecodeBase32(secret);
        try
        {
            byte[] counter = new byte[8];
            BinaryPrimitives.WriteInt64BigEndian(counter, time / period);
            using HMAC hmac = algorithm switch
            {
                "SHA1" => new HMACSHA1(key), "SHA256" => new HMACSHA256(key), "SHA512" => new HMACSHA512(key),
                _ => throw new InvalidOperationException()
            };
            byte[] hash = hmac.ComputeHash(counter);
            int offset = hash[^1] & 15;
            uint binary = BinaryPrimitives.ReadUInt32BigEndian(hash.AsSpan(offset, 4)) & 0x7fffffff;
            uint modulus = digits == 6 ? 1000000u : digits == 7 ? 10000000u : 100000000u;
            return (binary % modulus).ToString("D" + digits, System.Globalization.CultureInfo.InvariantCulture);
        }
        finally { CryptographicOperations.ZeroMemory(key); }
    }

    private static byte[] DecodeBase32(string input)
    {
        if (input == null || input.Length < 16 || input.Length > 256) throw new InvalidOperationException();
        string canonical = new string(input.Where(c => !char.IsWhiteSpace(c) && c != '-').Select(char.ToUpperInvariant).ToArray());
        string text = canonical.TrimEnd('=');
        int remainder = text.Length % 8;
        if (!(remainder is 0 or 2 or 4 or 5 or 7) ||
            (canonical.Length != text.Length && (canonical.Length % 8 != 0 || canonical.Length - text.Length >= 8)))
            throw new InvalidOperationException();
        using var output = new MemoryStream();
        uint bits = 0; int count = 0;
        foreach (char character in text)
        {
            int value = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".IndexOf(character);
            if (value < 0) throw new InvalidOperationException();
            bits = (bits << 5) | (uint)value;
            count += 5;
            if (count >= 8) { count -= 8; output.WriteByte((byte)(bits >> count)); bits &= (1u << count) - 1; }
        }
        if (output.Length < 10 || bits != 0) throw new InvalidOperationException();
        return output.ToArray();
    }

    private static ECDiffieHellman ImportKey(byte[] key)
    {
        if (key.Length != 65 || key[0] != 4) throw new CryptographicException();
        return ECDiffieHellman.Create(new ECParameters
        {
            Curve = ECCurve.NamedCurves.nistP256,
            Q = new ECPoint { X = key.AsSpan(1, 32).ToArray(), Y = key.AsSpan(33, 32).ToArray() }
        });
    }

    private static byte[] ExportKey(ECDiffieHellman key)
    {
        var point = key.ExportParameters(false).Q;
        return new byte[] { 4 }.Concat(point.X).Concat(point.Y).ToArray();
    }

    private static void WriteFrame(Stream stream, byte[] bytes)
    {
        if (bytes.Length == 0 || bytes.Length > 16384) throw new InvalidOperationException();
        byte[] length = new byte[4];
        BinaryPrimitives.WriteInt32BigEndian(length, bytes.Length);
        stream.Write(length);
        stream.Write(bytes);
        stream.Flush();
    }

    // Public RFC fixture only. This path never reads the Windows credential store.
    public static void SelfTest()
    {
        if (ComputeCode("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", "SHA1", 8, 30, 59) != "94287082")
            throw new InvalidOperationException();
        if (ComputeCode("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA====", "SHA256", 8, 30, 59) != "46119246")
            throw new InvalidOperationException();
        using var first = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        using var second = ImportKey(ExportKey(first));
        byte[] shared = first.DeriveRawSecretAgreement(second.PublicKey);
        if (shared.Length != 32) throw new InvalidOperationException();
        CryptographicOperations.ZeroMemory(shared);
    }

    public static string CreatePublicInteropFixture()
    {
        // Fixed public test key (scalar 1) and synthetic payload; no DPAPI access.
        byte[] macPoint = Convert.FromHexString("046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5");
        using var peer = ImportKey(macPoint);
        using var ephemeral = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        const string context = "bastion-token-migration-v1:OFFLINE-PUBLIC-FIXTURE";
        const string payload = "OFFLINE-NONLIVE-MIGRATION-PAYLOAD";
        byte[] aad = Encoding.UTF8.GetBytes(context);
        byte[] material = HKDF.DeriveKey(HashAlgorithmName.SHA256, ephemeral.DeriveRawSecretAgreement(peer.PublicKey), 64, new byte[32], aad);
        byte[] clear = Encoding.UTF8.GetBytes(payload);
        byte[] nonce = RandomNumberGenerator.GetBytes(12);
        byte[] box = new byte[12 + clear.Length + 16];
        nonce.CopyTo(box, 0);
        using (var aes = new AesGcm(material.AsSpan(0, 32), 16))
            aes.Encrypt(nonce, clear, box.AsSpan(12, clear.Length), box.AsSpan(12 + clear.Length, 16), aad);
        byte[] proof = HMACSHA256.HashData(material.AsSpan(32, 32), Encoding.UTF8.GetBytes("server-proof|" + context));
        return JsonSerializer.Serialize(new { context, payload, publicKey = Convert.ToBase64String(ExportKey(ephemeral)),
            envelope = Convert.ToBase64String(box), serverProof = Convert.ToBase64String(proof) });
    }
}
