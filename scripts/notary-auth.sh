#!/bin/bash
# Shared App Store Connect API key loader for scripts/build-work-mac.sh and
# scripts/release-work-mac.sh. Passing --key / --key-id / --issuer directly avoids
# macOS Keychain so notarization works headless or with the screen locked.

NOTARY_CONFIG="${NOTARY_CONFIG:-$HOME/.config/apple-notary/config}"
NOTARY_AUTH=()
NOTARY_DESC=""
NOTARY_ERROR=""

notary_trim_ws() {
    local v="$1"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}

load_notary_auth() {
    local profile="${NOTARY_PROFILE:-}"
    local key="${NOTARY_KEY:-}"
    local key_id="${NOTARY_KEY_ID:-}"
    local issuer="${NOTARY_ISSUER:-}"
    local key_from_config=0
    local config_dir
    config_dir="$(dirname "$NOTARY_CONFIG")"

    NOTARY_AUTH=()
    NOTARY_DESC=""
    NOTARY_ERROR=""

    if [ -n "$profile" ]; then
        NOTARY_AUTH=(--keychain-profile "$profile")
        NOTARY_DESC="keychain profile '$profile'"
        return 0
    fi

    if [ -e "$NOTARY_CONFIG" ]; then
        if [ ! -f "$NOTARY_CONFIG" ] || [ ! -r "$NOTARY_CONFIG" ]; then
            NOTARY_ERROR="Notary config is not readable: $NOTARY_CONFIG"
            return 2
        fi
        local line k v
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%$'\r'}"
            line="$(notary_trim_ws "$line")"
            [ -n "$line" ] || continue
            case "$line" in
                \#*) continue ;;
                export[[:space:]]*) line="$(notary_trim_ws "${line#export}")" ;;
            esac
            case "$line" in
                *=*) ;;
                *) continue ;;
            esac
            k="$(notary_trim_ws "${line%%=*}")"
            v="$(notary_trim_ws "${line#*=}")"
            case "$v" in
                \"*\")
                    if [ "${#v}" -ge 2 ]; then
                        v="${v#\"}"
                        v="${v%\"}"
                    fi
                    ;;
                \'*\')
                    if [ "${#v}" -ge 2 ]; then
                        v="${v#\'}"
                        v="${v%\'}"
                    fi
                    ;;
            esac
            case "$k" in
                NOTARY_KEY)
                    if [ -z "$key" ] && [ -n "$v" ]; then
                        key="$v"
                        key_from_config=1
                    fi
                    ;;
                NOTARY_KEY_ID) [ -n "$key_id" ] || key_id="$v" ;;
                NOTARY_ISSUER) [ -n "$issuer" ] || issuer="$v" ;;
            esac
        done < "$NOTARY_CONFIG"
    fi

    if [ -z "$key" ] && [ -n "$key_id" ]; then
        if [ -f "$config_dir/AuthKey_${key_id}.p8" ]; then
            key="$config_dir/AuthKey_${key_id}.p8"
        elif [ -f "$config_dir/AuthKey.p8" ]; then
            key="$config_dir/AuthKey.p8"
        fi
    fi

    if [ -n "$key" ]; then
        case "$key" in
            "~/"*) key="$HOME/${key:2}" ;;
            /*) ;;
            *)
                if [ "$key_from_config" -eq 1 ]; then
                    key="$config_dir/$key"
                fi
                ;;
        esac
    fi

    if [ -z "$key" ] && [ -z "$key_id" ] && [ -z "$issuer" ]; then
        NOTARY_ERROR="No notary API key configured (create $NOTARY_CONFIG with NOTARY_KEY_ID and NOTARY_ISSUER, plus AuthKey_<KEY_ID>.p8, or set NOTARY_KEY / NOTARY_KEY_ID / NOTARY_ISSUER)."
        return 1
    fi
    if [ -z "$key_id" ]; then
        NOTARY_ERROR="NOTARY_KEY_ID is not set (check $NOTARY_CONFIG or environment)."
        return 2
    fi
    if [ -z "$issuer" ]; then
        NOTARY_ERROR="NOTARY_ISSUER is not set (use an App Store Connect Team API key; check $NOTARY_CONFIG or environment)."
        return 2
    fi
    if [ -z "$key" ]; then
        NOTARY_ERROR="No AuthKey_${key_id}.p8 found in $config_dir (place the .p8 there or set NOTARY_KEY)."
        return 2
    fi
    if [ ! -f "$key" ] || [ ! -r "$key" ] || [ ! -s "$key" ]; then
        NOTARY_ERROR="Notary API key file is missing or unreadable: $key"
        return 2
    fi
    if ! grep -q -- '-----BEGIN PRIVATE KEY-----' "$key"; then
        NOTARY_ERROR="Notary API key is not a PEM .p8 private key: $key"
        return 2
    fi

    NOTARY_AUTH=(--key "$key" --key-id "$key_id" --issuer "$issuer")
    NOTARY_DESC="API key $key_id"
    return 0
}

print_notary_setup_hint() {
    local config_dir
    config_dir="$(dirname "$NOTARY_CONFIG")"
    cat >&2 <<EOF
  To set up Keychain-free API key notarization once on this Mac:
    1. In App Store Connect › Users and Access › Integrations › App Store Connect API › Team Keys,
       create a Team API key with the Developer role and download AuthKey_<KEY_ID>.p8.
    2. Put the key and config in $config_dir (chmod 700 dir, chmod 600 files):
         mkdir -p -m 700 "$config_dir"
         mv ~/Downloads/AuthKey_<KEY_ID>.p8 "$config_dir/"
         printf 'NOTARY_KEY_ID=<KEY_ID>\nNOTARY_ISSUER=<ISSUER_ID>\n' > "$NOTARY_CONFIG"
         chmod 600 "$config_dir/AuthKey_<KEY_ID>.p8" "$NOTARY_CONFIG"
EOF
}
