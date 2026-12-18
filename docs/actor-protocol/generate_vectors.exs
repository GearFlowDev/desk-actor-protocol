# Public test seeds only. Never use these keys for a real node.
alias Base, as: B
encode = fn value -> value |> :json.encode() |> IO.iodata_to_binary() end
signing_bytes = fn payload -> "desk-actors/1" <> <<0>> <> payload end
seed_a = :erlang.list_to_binary(Enum.to_list(0..31))
seed_b = :erlang.list_to_binary(Enum.to_list(32..63))
{public_a, key_a} = :crypto.generate_key(:eddsa, :ed25519, seed_a)
{public_b, key_b} = :crypto.generate_key(:eddsa, :ed25519, seed_b)
wrap = fn payload, key ->
  signature = :crypto.sign(:eddsa, :none, signing_bytes.(payload), [key, :ed25519])
  %{"payload" => payload, "signature" => B.url_encode64(signature, padding: false)}
end
digest = fn payload -> B.encode16(:crypto.hash(:sha256, signing_bytes.(payload)), case: :lower) end
message = %{
  "protocol" => "desk-actors/1", "id" => String.duplicate("1", 32),
  "kind" => "request", "type" => "protocol.hello.v1", "from" => "node:test-a", "to" => "node:test-b",
  "key_id" => "key:test-a/1", "created_at" => "2026-12-18T12:00:00.000Z",
  "expires_at" => "2026-12-18T12:05:00.000Z", "priority" => "normal",
  "correlation_id" => String.duplicate("1", 32), "causation_id" => :null,
  "body" => %{"profiles" => ["core/1"], "max_wire_bytes" => 65536}
}
payload = encode.(message)
envelope = wrap.(payload, key_a)
receipt = %{message |
  "id" => String.duplicate("2", 32), "kind" => "receipt", "type" => "delivery.receipt.v1",
  "from" => "node:test-b", "to" => "node:test-a", "key_id" => "key:test-b/1",
  "expires_at" => :null, "priority" => "normal",
  "correlation_id" => :null, "causation_id" => message["id"],
  "body" => %{"message_id" => message["id"], "payload_sha256" => digest.(payload),
              "status" => "stored", "code" => :null, "retry_after_ms" => :null}}
receipt_with = fn id, changes -> %{receipt | "id" => String.duplicate(id, 32), "body" => Map.merge(receipt["body"], changes)} end
changed = encode.(Map.put(message, "priority", "urgent"))
duplicate_key = "{\"id\":\"" <> message["id"] <> "\"," <> String.trim_leading(payload, "{")
unknown_type = %{message | "id" => String.duplicate("3", 32), "correlation_id" => String.duplicate("3", 32),
  "type" => "example.unknown.v1", "body" => %{"anything" => 1}}
wrong_recipient = %{message | "id" => String.duplicate("4", 32), "correlation_id" => String.duplicate("4", 32),
  "to" => "node:test-c"}
# "response" says how the receiver answers: a signed receipt, an unsigned transport
# rejection (core section 3), or "local" for a receipt that the sender applies.
vectors = [
  %{"name" => "hello-valid", "envelope" => envelope, "schema_valid" => true, "response" => "signed_receipt",
    "signature_valid" => true, "expected" => "stored", "payload_sha256" => digest.(payload)},
  %{"name" => "hello-duplicate", "prior" => ["hello-valid"], "envelope" => envelope, "response" => "signed_receipt",
    "schema_valid" => true, "signature_valid" => true, "expected" => "duplicate"},
  %{"name" => "receipt-valid", "prior" => ["hello-valid"], "envelope" => wrap.(encode.(receipt), key_b), "response" => "local",
    "schema_valid" => true, "signature_valid" => true, "expected" => "release-matching-outbox-record"},
  %{"name" => "tampered-priority", "envelope" => Map.put(envelope, "payload", changed), "response" => "transport_rejection",
    "schema_valid" => true, "signature_valid" => false, "expected" => "unauthenticated"},
  %{"name" => "changed-content-same-id", "prior" => ["hello-valid"], "envelope" => wrap.(changed, key_a), "response" => "signed_receipt",
    "schema_valid" => true, "signature_valid" => true, "expected" => "id_conflict"},
  %{"name" => "expired-first-delivery", "evaluated_at" => "2026-12-18T12:05:00.000Z", "envelope" => envelope, "response" => "signed_receipt",
    "schema_valid" => true, "signature_valid" => true, "expected" => "expired"},
  %{"name" => "expired-known-duplicate", "prior" => ["hello-valid"], "evaluated_at" => "2026-12-18T12:05:00.000Z", "response" => "signed_receipt",
    "envelope" => envelope, "schema_valid" => true, "signature_valid" => true, "expected" => "duplicate"},
  %{"name" => "missing-priority", "envelope" => wrap.(encode.(Map.delete(message, "priority")), key_a), "response" => "signed_receipt",
    "schema_valid" => false, "signature_valid" => true, "expected" => "invalid_schema"},
  %{"name" => "duplicate-json-key", "envelope" => wrap.(duplicate_key, key_a), "response" => "transport_rejection",
    "schema_valid" => false, "signature_valid" => true, "expected" => "invalid_envelope"},
  %{"name" => "receipt-wrong-digest", "prior" => ["hello-valid"], "response" => "local",
    "envelope" => wrap.(encode.(put_in(receipt, ["body", "payload_sha256"], String.duplicate("0", 64))), key_b),
    "schema_valid" => true, "signature_valid" => true, "expected" => "retain-outbox-record"},
  %{"name" => "unknown-type-request", "envelope" => wrap.(encode.(unknown_type), key_a), "response" => "signed_receipt",
    "schema_valid" => true, "signature_valid" => true, "expected" => "stored",
    "then" => "one request.refused.v1 with code unsupported_type"},
  %{"name" => "wrong-recipient", "envelope" => wrap.(encode.(wrong_recipient), key_a), "response" => "transport_rejection",
    "schema_valid" => true, "signature_valid" => true, "expected" => "wrong_recipient"},
  %{"name" => "receipt-retry-overloaded", "prior" => ["hello-valid"], "response" => "local",
    "envelope" => wrap.(encode.(receipt_with.("5", %{"status" => "retry", "code" => "overloaded", "retry_after_ms" => 2000})), key_b),
    "schema_valid" => true, "signature_valid" => true, "expected" => "keep-pending-and-wait-2000-ms"},
  %{"name" => "receipt-rejected-forbidden", "prior" => ["hello-valid"], "response" => "local",
    "envelope" => wrap.(encode.(receipt_with.("6", %{"status" => "rejected", "code" => "forbidden"})), key_b),
    "schema_valid" => true, "signature_valid" => true, "expected" => "mark-rejected-and-stop-sending"},
  %{"name" => "receipt-with-expiry", "prior" => ["hello-valid"], "response" => "local",
    "envelope" => wrap.(encode.(%{receipt | "id" => String.duplicate("7", 32), "expires_at" => message["expires_at"]}), key_b),
    "schema_valid" => false, "signature_valid" => true, "expected" => "retain-outbox-record"},
  %{"name" => "receipt-transport-code", "prior" => ["hello-valid"], "response" => "local",
    "envelope" => wrap.(encode.(receipt_with.("8", %{"status" => "rejected", "code" => "wrong_recipient"})), key_b),
    "schema_valid" => false, "signature_valid" => true, "expected" => "retain-outbox-record"}
]
document = %{
  "test_only" => true, "protocol" => "desk-actors/1", "hello_profile" => "core/1", "evaluated_at" => "2026-12-18T12:00:01.000Z",
  "keys" => [
    %{"node" => "node:test-a", "key_id" => "key:test-a/1", "public_key_hex" => B.encode16(public_a, case: :lower),
      "public_test_seed_hex" => B.encode16(seed_a, case: :lower)},
    %{"node" => "node:test-b", "key_id" => "key:test-b/1", "public_key_hex" => B.encode16(public_b, case: :lower),
      "public_test_seed_hex" => B.encode16(seed_b, case: :lower)}],
  "vectors" => vectors
}
path = Path.join(__DIR__, "core-vectors.json")
File.write!(path, encode.(document) <> "\n")
IO.puts("Wrote #{length(vectors)} public test vectors to #{path}")
