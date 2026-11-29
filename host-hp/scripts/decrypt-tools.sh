#!/usr/bin/env bash
# Multi-method decryption and test-decryption helper for HP Pavilion 17-g111nz.
# Supports OpenSSL, age, GPG, LUKS/dm-crypt, and test-vector encodings/ciphers,
# plus an end-to-end `self-test` mode for testing decryption pipelines.
set -euo pipefail

MOCK_MODE="${MOCK_MODE:-0}"
DECRYPT_TEST_MODE="${DECRYPT_TEST_MODE:-0}"
DECRYPT_WORK_DIR="${DECRYPT_WORK_DIR:-/tmp/decrypt-test}"
LUKS_MAPPER_NAME="${LUKS_MAPPER_NAME:-test_crypt_vol}"
AGE_KEY_FILE="${AGE_KEY_FILE:-}"
GPG_HOME="${GPG_HOME:-}"

if [[ -f /etc/default/hp-net-tune ]]; then
  # shellcheck disable=SC1091
  source /etc/default/hp-net-tune
elif [[ -f "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/etc/default/hp-net-tune" ]]; then
  # shellcheck disable=SC1091
  source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/etc/default/hp-net-tune"
fi

if [[ "$MOCK_MODE" == "1" ]]; then
  echo "decrypt-tools: mock mode (openssl, age, gpg, luks/cryptsetup, test-vectors, self-test)"
  exit 0
fi

usage() {
  cat <<EOF
Usage: $0 <command> [args...]
Commands:
  openssl-sym <in.enc> <out.dec> <passphrase> [cipher]   Decrypt symmetric OpenSSL file (default: aes-256-cbc)
  openssl-pkey <in.enc> <out.dec> <privkey.pem>            Decrypt asymmetric/SMIME/envelope data with private key
  age-dec <in.age> <out.dec> [identity_file]               Decrypt an 'age' file
  gpg-dec <in.gpg> <out.dec> [passphrase]                  Decrypt a GPG/PGP file
  luks-open <image_or_dev> [mapper_name] [keyfile]         Open LUKS/dm-crypt volume via cryptsetup
  luks-close [mapper_name]                                 Close open LUKS/dm-crypt volume
  test-codec <b64|hex|xor> <input> [key_or_hex]            Decode test-vector encodings/XOR streams
  self-test                                                Run end-to-end encryption + decryption test vectors
EOF
  exit 1
}

cmd="${1:-}"
[[ -n "$cmd" ]] || usage

case "$cmd" in
  openssl-sym)
    in_f="${2:?missing input file}"
    out_f="${3:?missing output file}"
    pass="${4:?missing passphrase}"
    cipher="${5:-aes-256-cbc}"
    command -v openssl >/dev/null 2>&1 || { echo "ERROR: openssl not installed" >&2; exit 1; }
    openssl enc -d "-${cipher}" -pbkdf2 -in "$in_f" -out "$out_f" -pass "pass:${pass}"
    ;;

  openssl-pkey)
    in_f="${2:?missing input file}"
    out_f="${3:?missing output file}"
    key_f="${4:?missing private key PEM}"
    command -v openssl >/dev/null 2>&1 || { echo "ERROR: openssl not installed" >&2; exit 1; }
    openssl pkeyutl -decrypt -inkey "$key_f" -in "$in_f" -out "$out_f"
    ;;

  age-dec)
    in_f="${2:?missing .age file}"
    out_f="${3:?missing output file}"
    id_f="${4:-$AGE_KEY_FILE}"
    command -v age >/dev/null 2>&1 || { echo "ERROR: age not installed" >&2; exit 1; }
    if [[ -n "$id_f" ]]; then
      age --decrypt -i "$id_f" -o "$out_f" "$in_f"
    else
      age --decrypt -o "$out_f" "$in_f"
    fi
    ;;

  gpg-dec)
    in_f="${2:?missing .gpg file}"
    out_f="${3:?missing output file}"
    pass="${4:-}"
    command -v gpg >/dev/null 2>&1 || { echo "ERROR: gpg not installed" >&2; exit 1; }
    gpg_args=(--batch --yes --decrypt)
    [[ -n "$GPG_HOME" ]] && gpg_args+=(--homedir "$GPG_HOME")
    if [[ -n "$pass" ]]; then
      gpg_args+=(--pinentry-mode loopback --passphrase "$pass")
    fi
    gpg "${gpg_args[@]}" -o "$out_f" "$in_f"
    ;;

  luks-open)
    dev_f="${2:?missing LUKS image/device}"
    mapper="${3:-$LUKS_MAPPER_NAME}"
    key_f="${4:-}"
    command -v cryptsetup >/dev/null 2>&1 || { echo "ERROR: cryptsetup not installed" >&2; exit 1; }
    if [[ -n "$key_f" ]]; then
      cryptsetup open --type luks --key-file "$key_f" "$dev_f" "$mapper"
    else
      cryptsetup open --type luks "$dev_f" "$mapper"
    fi
    ;;

  luks-close)
    mapper="${2:-$LUKS_MAPPER_NAME}"
    command -v cryptsetup >/dev/null 2>&1 || { echo "ERROR: cryptsetup not installed" >&2; exit 1; }
    cryptsetup close "$mapper"
    ;;

  test-codec)
    mode="${2:?missing codec mode (b64|hex|xor)}"
    payload="${3:?missing input}"
    extra="${4:-}"
    python3 - "$mode" "$payload" "$extra" <<'PY'
import base64, sys
mode, payload, extra = sys.argv[1], sys.argv[2], sys.argv[3]
if mode == "b64":
    print(base64.b64decode(payload).decode("utf-8", errors="replace"))
elif mode == "hex":
    print(bytes.fromhex(payload).decode("utf-8", errors="replace"))
elif mode == "xor":
    key = (extra or "testkey").encode("utf-8")
    raw = bytes.fromhex(payload)
    out = bytes(raw[i] ^ key[i % len(key)] for i in range(len(raw)))
    print(out.decode("utf-8", errors="replace"))
else:
    raise SystemExit(f"Unsupported test-codec mode: {mode}")
PY
    ;;

  self-test)
    mkdir -p "$DECRYPT_WORK_DIR"
    plain_msg="DECRYPT_SELF_TEST_OK_5S_MEDIA"
    plain_file="${DECRYPT_WORK_DIR}/plain.txt"
    printf '%s
' "$plain_msg" > "$plain_file"
    tested=0

    # Test 1: Base64 & Hex & XOR test vectors
    b64_enc="$(python3 -c 'import base64,sys; print(base64.b64encode(sys.argv[1].encode()).decode())' "$plain_msg")"
    [[ "$(bash "$0" test-codec b64 "$b64_enc")" == "$plain_msg" ]] && tested=$((tested + 1))

    hex_enc="$(python3 -c 'import sys; print(sys.argv[1].encode().hex())' "$plain_msg")"
    [[ "$(bash "$0" test-codec hex "$hex_enc")" == "$plain_msg" ]] && tested=$((tested + 1))

    xor_hex="$(python3 -c 'import sys; m,k=sys.argv[1].encode(),b"key123"; print(bytes(m[i]^k[i%len(k)] for i in range(len(m))).hex())' "$plain_msg")"
    [[ "$(bash "$0" test-codec xor "$xor_hex" "key123")" == "$plain_msg" ]] && tested=$((tested + 1))

    # Test 2: OpenSSL symmetric AES-256-CBC & AES-256-GCM if installed
    if command -v openssl >/dev/null 2>&1; then
      for ciph in aes-256-cbc aes-256-gcm; do
        enc_f="${DECRYPT_WORK_DIR}/test_${ciph}.enc"
        dec_f="${DECRYPT_WORK_DIR}/test_${ciph}.dec"
        if openssl enc -e "-${ciph}" -pbkdf2 -in "$plain_file" -out "$enc_f" -pass "pass:testpass123" 2>/dev/null; then
          bash "$0" openssl-sym "$enc_f" "$dec_f" "testpass123" "$ciph"
          grep -qx "$plain_msg" "$dec_f"
          tested=$((tested + 1))
        fi
      done
    fi

    # Test 3: GPG symmetric test if installed
    if command -v gpg >/dev/null 2>&1; then
      gpg_dir="${DECRYPT_WORK_DIR}/gnupg"
      mkdir -p "$gpg_dir" && chmod 700 "$gpg_dir"
      gpg_enc="${DECRYPT_WORK_DIR}/test.gpg"
      gpg_dec="${DECRYPT_WORK_DIR}/test_gpg.dec"
      if GPG_HOME="$gpg_dir" gpg --homedir "$gpg_dir" --batch --yes --pinentry-mode loopback            --passphrase "gpgtestpass" --symmetric --cipher-algo AES256 -o "$gpg_enc" "$plain_file" 2>/dev/null; then
        GPG_HOME="$gpg_dir" bash "$0" gpg-dec "$gpg_enc" "$gpg_dec" "gpgtestpass"
        grep -qx "$plain_msg" "$gpg_dec"
        tested=$((tested + 1))
      fi
    fi

    # Test 4: age test if installed
    if command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then
      age_key="${DECRYPT_WORK_DIR}/age.key"
      age_enc="${DECRYPT_WORK_DIR}/test.age"
      age_dec="${DECRYPT_WORK_DIR}/test_age.dec"
      age-keygen -o "$age_key" 2>/dev/null
      pub_key="$(grep -E '^# public key:' "$age_key" | awk '{print $NF}')"
      if [[ -n "$pub_key" ]] && age -r "$pub_key" -o "$age_enc" "$plain_file" 2>/dev/null; then
        bash "$0" age-dec "$age_enc" "$age_dec" "$age_key"
        grep -qx "$plain_msg" "$age_dec"
        tested=$((tested + 1))
      fi
    fi

    echo "decrypt-tools self-test passed ($tested cipher/codec checks verified)"
    ;;

  *)
    usage
    ;;
esac
