#!/usr/bin/env ruby
# frozen_string_literal: true
#
# BSD 2-Clause License
# Copyright (c) 2026, The FreeBSD Project
#
# Generate OpenPGP Web Key Directory (WKD, draft-koch-openpgp-webkey-service)
# files under .well-known/openpgpkey/hu/ from @FreeBSD.org keys in
# documentation/static/pgpkeys/.
#
# Usage:
#   generate-wkd.rb [pgpkeys_dir [output_dir]]
#
# Defaults:
#   pgpkeys_dir: ../documentation/static/pgpkeys
#   output_dir:  public/.well-known/openpgpkey
#
# Security & validation notes:
# - No cryptographic signature verification is performed here. Trust comes
#   from commit access to the repository, and WKD clients verify all OpenPGP
#   signatures themselves.
# - The target local-part is derived strictly from the lowercase .key filename
#   so one key file can never publish or overwrite another user's WKD entry.
# - ASCII armor blocks are checked with strict Base64 decoding and RFC 4880
#   CRC24 checksum verification before packet parsing.
# - Expiration and revocation filtering are heuristic checks on unverified
#   packet metadata; the script fails closed on any key/subkey revocation
#   packet (0x20, 0x28) regardless of issuer (including designated revokers)
#   or signature version (v3, v4, or newer), and on self-issued or
#   unknown-issuer UID certification revocations (0x30).
# - Non-matching UIDs, third-party signatures, User Attributes (photos), and
#   expired/revoked subkeys are stripped from the emitted binary keys.
#
# Uses only Ruby standard library (no external gems or gpg binary required).
#

require "base64"
require "digest/sha1"
require "fileutils"

DOMAIN = "freebsd.org"
ZBASE32_ALPHABET = "ybndrfg8ejkmcpqxot1uwisza345h769"
VALID_LOCAL_RE = /\A[a-z0-9._+-]+\z/
UID_EMAIL_RE = /\A[^<>]*<([^<>\s]+)>\z/

# OpenPGP packet tags (RFC 4880 Section 4.3)
TAG_SIGNATURE     = 2
TAG_PUBLIC_KEY    = 6
TAG_USER_ID       = 13
TAG_PUBLIC_SUBKEY = 14
TAG_USER_ATTR     = 17

# OpenPGP signature types (RFC 4880 Section 5.2.1)
SIG_UID_CERTS     = (0x10..0x13)
SIG_SUBKEY_BIND   = 0x18
SIG_DIRECT_KEY    = 0x1f
SIG_KEY_REVOKE    = 0x20
SIG_SUBKEY_REVOKE = 0x28
SIG_CERT_REVOKE   = 0x30

# OpenPGP signature subpacket types (RFC 4880 Section 5.2.3.1 / RFC 9580)
SUBPKT_CREATION_TIME  = 2
SUBPKT_SIG_EXPIRATION = 3
SUBPKT_KEY_EXPIRATION = 9
SUBPKT_ISSUER_KEYID   = 16
SUBPKT_ISSUER_FPR     = 33

# Compute the WKD z-base-32(SHA-1(lowercase_ascii(local_part))) hash
# (draft-koch-openpgp-webkey-service Section 3.1).
def wkd_hash(local_part)
  digest = Digest::SHA1.digest(local_part.downcase(:ascii))
  bits = digest.unpack1("B*")
  (0...160).step(5).map { |i| ZBASE32_ALPHABET[bits[i, 5].to_i(2)] }.join
end

# Compute RFC 4880 Section 6.1 CRC-24 over a binary OpenPGP buffer.
def crc24(bin)
  crc = 0xB704CE
  bin.each_byte do |b|
    crc ^= (b << 16)
    8.times do
      crc <<= 1
      crc ^= 0x1864CFB if (crc & 0x1000000) != 0
    end
  end
  crc & 0xFFFFFF
end

# Return true if an OpenPGP relative expiration duration (seconds after
# base_time) is non-zero and has elapsed relative to now.
def expired?(base_time, rel_exp, now)
  !rel_exp.nil? && rel_exp > 0 && (base_time + rel_exp) < now
end

# Parse a binary OpenPGP packet stream into an array of [tag, body, raw]
# tuples, supporting both old-format (RFC 4880 4.2.1) and new-format
# (RFC 4880 4.2.2) packet headers. Raises on malformed/truncated input or
# unsupported partial-body lengths.
def parse_packets(bin)
  pkts = []
  i = 0
  n = bin.bytesize
  while i < n
    b0 = bin.getbyte(i)
    raise "invalid packet header byte 0x#{b0.to_s(16)}" if (b0 & 0x80) == 0

    start = i
    if (b0 & 0x40) != 0
      # New-format packet header
      tag = b0 & 0x3f
      i += 1
      raise "truncated new-format packet length" if i >= n

      b1 = bin.getbyte(i)
      i += 1
      if b1 < 192
        len = b1
      elsif b1 < 224
        raise "truncated 2-octet packet length" if i >= n

        b2 = bin.getbyte(i)
        i += 1
        len = ((b1 - 192) << 8) + b2 + 192
      elsif b1 == 255
        raise "truncated 5-octet packet length" if i + 4 > n

        len = bin.byteslice(i, 4).unpack1("N")
        i += 4
      else
        raise "partial body length packets are not supported"
      end
    else
      # Old-format packet header
      tag = (b0 >> 2) & 0x0f
      lt = b0 & 0x03
      i += 1
      case lt
      when 0
        raise "truncated 1-octet packet length" if i >= n

        len = bin.getbyte(i)
        i += 1
      when 1
        raise "truncated 2-octet packet length" if i + 2 > n

        len = bin.byteslice(i, 2).unpack1("n")
        i += 2
      when 2
        raise "truncated 4-octet packet length" if i + 4 > n

        len = bin.byteslice(i, 4).unpack1("N")
        i += 4
      when 3
        len = n - i
      end
    end

    raise "truncated packet body" if len < 0 || i + len > n

    body = bin.byteslice(i, len)
    raw = bin.byteslice(start, (i + len) - start)
    i += len
    pkts << [tag, body, raw]
  end
  pkts
end

# Parse a v4 signature subpacket area (RFC 4880 Section 5.2.3.1) into a
# hash mapping subpacket type (critical bit cleared) to its raw payload.
def parse_subpackets(buf)
  res = {}
  i = 0
  n = buf.bytesize
  while i < n
    b1 = buf.getbyte(i)
    i += 1
    if b1 < 192
      len = b1
    elsif b1 < 255
      break if i >= n

      b2 = buf.getbyte(i)
      i += 1
      len = ((b1 - 192) << 8) + b2 + 192
    else
      break if i + 4 > n

      len = buf.byteslice(i, 4).unpack1("N")
      i += 4
    end
    break if len < 1 || i + len > n

    stype = buf.getbyte(i) & 0x7f
    res[stype] = buf.byteslice(i + 1, len - 1)
    i += len
  end
  res
end

# Extract version, signature type, timestamps, expiration, and issuer fields
# from an OpenPGP Signature packet body (v3, v4, or minimal v5+ fallback).
def parse_sig(body)
  return nil if body.bytesize < 2

  ver = body.getbyte(0)
  if ver == 3
    # RFC 4880 Section 5.2.2: v3 signature with fixed 5-byte hashed material
    return nil if body.bytesize < 19 || body.getbyte(1) != 5

    return {
      ver: 3,
      sigtype: body.getbyte(2),
      ctime: body.byteslice(3, 4).unpack1("N"),
      kexp: nil,
      sexp: nil,
      issuer: body.byteslice(7, 8),
      issuer_fpr: nil,
    }
  elsif ver == 4
    # RFC 4880 Section 5.2.3: v4 signature with hashed and unhashed subpackets
    return nil if body.bytesize < 8

    sigtype = body.getbyte(1)
    hlen = body.byteslice(4, 2).unpack1("n")
    return nil if 6 + hlen + 2 > body.bytesize

    hashed = parse_subpackets(body.byteslice(6, hlen))
    ulen_off = 6 + hlen
    ulen = body.byteslice(ulen_off, 2).unpack1("n")
    return nil if ulen_off + 2 + ulen > body.bytesize

    unhashed = parse_subpackets(body.byteslice(ulen_off + 2, ulen))

    ctime_b = hashed[SUBPKT_CREATION_TIME]
    kexp_b = hashed[SUBPKT_KEY_EXPIRATION]
    sexp_b = hashed[SUBPKT_SIG_EXPIRATION]
    issuer_b = hashed[SUBPKT_ISSUER_KEYID] || unhashed[SUBPKT_ISSUER_KEYID]
    fpr_b = hashed[SUBPKT_ISSUER_FPR]

    return {
      ver: 4,
      sigtype: sigtype,
      ctime: (ctime_b && ctime_b.bytesize == 4) ? ctime_b.unpack1("N") : 0,
      kexp: (kexp_b && kexp_b.bytesize == 4) ? kexp_b.unpack1("N") : nil,
      sexp: (sexp_b && sexp_b.bytesize == 4) ? sexp_b.unpack1("N") : nil,
      issuer: (issuer_b && issuer_b.bytesize == 8) ? issuer_b : nil,
      issuer_fpr: (fpr_b && fpr_b.bytesize == 21 && fpr_b.getbyte(0) == 4) ? fpr_b.byteslice(1, 20) : nil,
    }
  else
    # Newer/unknown signature versions (e.g. v5/v6) still carry sigtype at byte 1.
    # Return minimal info so revocation checks fail closed.
    return {
      ver: ver,
      sigtype: body.getbyte(1),
      ctime: 0,
      kexp: nil,
      sexp: nil,
      issuer: nil,
      issuer_fpr: nil,
    }
  end
end

# Compute v4 key fingerprint (RFC 4880 Section 12.2), 64-bit key ID, and
# creation timestamp from a Public-Key or Public-Subkey packet body.
def key_v4_info(body)
  return nil unless body.bytesize >= 6 && body.getbyte(0) == 4

  ctime = body.byteslice(1, 4).unpack1("N")
  fpr = Digest::SHA1.digest([0x99, body.bytesize].pack("Cn") + body)
  { fpr: fpr, keyid: fpr.byteslice(12, 8), ctime: ctime }
end

# Return true if the signature's claimed issuer matches the given v4 key.
def self_sig?(sig, key_info)
  return true if sig[:issuer_fpr] && sig[:issuer_fpr] == key_info[:fpr]
  return true if sig[:issuer] && sig[:issuer] == key_info[:keyid]

  false
end

# Extract and validate all ASCII-armored PGP PUBLIC KEY BLOCK sections from
# a .key file, checking strict Base64 syntax and RFC 4880 CRC-24 checksums.
def extract_armored_blocks(text, filename)
  blocks = []
  text.scan(/-----BEGIN PGP PUBLIC KEY BLOCK-----(.*?)-----END PGP PUBLIC KEY BLOCK-----/m) do |m|
    lines = m[0].lines.map(&:strip)
    lines.shift while lines.first == ""
    if lines.first =~ /\A[A-Za-z-]+:/
      blank = lines.index("")
      lines = blank ? lines[(blank + 1)..-1] : []
    end

    crc_lines = lines.select { |l| l.start_with?("=") }
    b64 = lines.reject { |l| l.empty? || l.start_with?("=") }.join
    next if b64.empty?

    begin
      bin = Base64.strict_decode64(b64)
    rescue ArgumentError => e
      warn "generate-wkd.rb: invalid base64 in #{filename}: #{e.message}"
      next
    end

    unless crc_lines.size == 1 && crc_lines[0].bytesize == 5
      warn "generate-wkd.rb: missing or malformed CRC24 in #{filename}"
      next
    end

    begin
      crc_bytes = Base64.strict_decode64(crc_lines[0][1..])
    rescue ArgumentError
      warn "generate-wkd.rb: invalid CRC24 base64 in #{filename}"
      next
    end

    unless crc_bytes.bytesize == 3
      warn "generate-wkd.rb: invalid CRC24 length in #{filename}"
      next
    end

    expected_crc = (crc_bytes.getbyte(0) << 16) | (crc_bytes.getbyte(1) << 8) | crc_bytes.getbyte(2)
    if crc24(bin) != expected_crc
      warn "generate-wkd.rb: CRC24 mismatch in #{filename}"
      next
    end

    blocks << bin
  end
  blocks
end

# Filter a single Transferable Public Key's packet list for expected_local@DOMAIN
# and store a minimal stripped binary key in out_by_fpr[fpr_hex] if it is
# non-revoked, unexpired, and carries a matching UID.
def process_key_packets(kpkts, expected_local, now, out_by_fpr)
  return if kpkts.empty?

  primary_raw = kpkts[0][2]
  kinfo = key_v4_info(kpkts[0][1])
  return unless kinfo

  key_revoked = false
  direct_sigs = []
  uids = []
  subkeys = []

  state = :primary
  cur_uid = nil
  cur_sub = nil

  kpkts[1..-1].each do |tag, body, raw|
    case tag
    when TAG_USER_ID
      state = :uid
      uid_str = body.dup.force_encoding("UTF-8")
      matches_expected = false
      if uid_str.valid_encoding? && uid_str =~ UID_EMAIL_RE
        email = $1
        if email.ascii_only? && email.count("@") == 1
          lp, dom = email.split("@", 2)
          matches_expected = (dom.downcase(:ascii) == DOMAIN && lp.downcase(:ascii) == expected_local)
        end
      end
      cur_uid = { raw: raw, matches: matches_expected, revoked: false, sigs: [] }
      uids << cur_uid
    when TAG_PUBLIC_SUBKEY
      state = :subkey
      sinfo = key_v4_info(body)
      cur_sub = sinfo ? { raw: raw, ctime: sinfo[:ctime], revoked: false, sigs: [] } : nil
      subkeys << cur_sub if cur_sub
    when TAG_USER_ATTR
      # Strip User Attribute packets (e.g. JPEG photos) for minimal WKD output
      state = :uattr
    when TAG_SIGNATURE
      s = parse_sig(body)
      next unless s

      # Fail closed on any key/subkey revocation regardless of issuer
      # (including designated revokers) or signature version (v3, v4, or newer).
      # For UID certification revocations (0x30), ignore third-party certifier
      # revocations (which only revoke that third party's own certification),
      # but fail closed on self-issued or unknown-issuer 0x30 packets.
      if s[:sigtype] == SIG_KEY_REVOKE
        key_revoked = true
        next
      elsif state == :subkey && cur_sub && s[:sigtype] == SIG_SUBKEY_REVOKE
        cur_sub[:revoked] = true
        next
      elsif state == :uid && cur_uid && s[:sigtype] == SIG_CERT_REVOKE &&
            (self_sig?(s, kinfo) || (s[:issuer].nil? && s[:issuer_fpr].nil?))
        cur_uid[:revoked] = true
        next
      end

      # Only v4 self-signatures are kept for emitted certifications/bindings.
      next unless s[:ver] == 4 && self_sig?(s, kinfo)

      if state == :primary && s[:sigtype] == SIG_DIRECT_KEY
        direct_sigs << [s, raw]
      elsif state == :uid && cur_uid && SIG_UID_CERTS.include?(s[:sigtype])
        cur_uid[:sigs] << [s, raw]
      elsif state == :subkey && cur_sub && s[:sigtype] == SIG_SUBKEY_BIND
        cur_sub[:sigs] << [s, raw]
      end
    end
  end

  return if key_revoked

  latest_dk = direct_sigs.max_by { |s, _| s[:ctime] }
  dk_exp = latest_dk ? latest_dk[0][:kexp] : nil
  return if expired?(kinfo[:ctime], dk_exp, now)

  # Collect matching, non-revoked, unexpired <expected_local@freebsd.org> UIDs
  # and check primary key expiration from their self-signatures.
  matching_uid_blobs = []
  uids.each do |u|
    next unless u[:matches] && !u[:revoked]

    latest = u[:sigs].max_by { |s, _| s[:ctime] }
    next unless latest

    usig, uraw = latest
    next if expired?(usig[:ctime], usig[:sexp], now)

    # Key expiration from this UID's self-sig (falling back to direct-key sig)
    eff_kexp = usig[:kexp].nil? ? dk_exp : usig[:kexp]
    next if expired?(kinfo[:ctime], eff_kexp, now)

    matching_uid_blobs << (u[:raw] + uraw)
  end

  return if matching_uid_blobs.empty?

  # Collect non-revoked, non-expired subkeys with their latest binding sig
  valid_subkey_bytes = String.new(encoding: Encoding::BINARY)
  subkeys.each do |sub|
    next if sub[:revoked]

    latest_bind = sub[:sigs].max_by { |s, _| s[:ctime] }
    next unless latest_bind

    bsig, braw = latest_bind
    next if expired?(sub[:ctime], bsig[:kexp], now)
    next if expired?(bsig[:ctime], bsig[:sexp], now)

    valid_subkey_bytes << sub[:raw] << braw
  end

  direct_bytes = latest_dk ? latest_dk[1] : String.new(encoding: Encoding::BINARY)
  fpr_hex = kinfo[:fpr].unpack1("H*")
  tpk = String.new(encoding: Encoding::BINARY)
  tpk << primary_raw << direct_bytes
  matching_uid_blobs.each { |blob| tpk << blob }
  tpk << valid_subkey_bytes
  out_by_fpr[fpr_hex] = tpk
end

def main(argv)
  pgpkeys_dir = argv[0] || File.expand_path("../../documentation/static/pgpkeys", __dir__)
  output_dir = argv[1] || File.expand_path("../public/.well-known/openpgpkey", __dir__)

  unless Dir.exist?(pgpkeys_dir)
    warn "generate-wkd.rb: #{pgpkeys_dir} not found, skipping WKD generation."
    return 0
  end

  now = Time.now.to_i
  wkd_keys = {}

  Dir.glob(File.join(pgpkeys_dir, "*.key")).sort.each do |key_file|
    filename = File.basename(key_file)
    begin
      st = File.lstat(key_file)
      unless st.file?
        warn "generate-wkd.rb: skipping non-regular file #{filename}"
        next
      end

      expected_local = File.basename(key_file, ".key")
      unless expected_local.match?(VALID_LOCAL_RE)
        warn "generate-wkd.rb: skipping non-lowercase or invalid filename #{filename}"
        next
      end

      txt = File.read(key_file, encoding: "binary")
      out_by_fpr = {}
      extract_armored_blocks(txt, filename).each do |bin|
        pkts = parse_packets(bin)

        # Split packet stream into individual Transferable Public Keys (tag 6)
        keys = []
        pkts.each do |p|
          keys << [] if p[0] == TAG_PUBLIC_KEY
          keys.last << p if keys.last
        end
        keys.each { |kpkts| process_key_packets(kpkts, expected_local, now, out_by_fpr) }
      end

      wkd_keys[expected_local] = out_by_fpr unless out_by_fpr.empty?
    rescue => e
      warn "generate-wkd.rb: skipping #{filename}: #{e.message}"
      next
    end
  end

  hu_dir = File.join(output_dir, "hu")
  policy_file = File.join(output_dir, "policy")
  [File.dirname(output_dir), output_dir, hu_dir, policy_file].each do |path|
    if File.symlink?(path)
      raise "generate-wkd.rb: refusing to write through symlink #{path}"
    end
  end

  FileUtils.rm_rf(hu_dir)
  FileUtils.mkdir_p(hu_dir)

  wkd_keys.each do |local, fpr_map|
    hash = wkd_hash(local)
    data = String.new(encoding: Encoding::BINARY)
    fpr_map.keys.sort.each { |fpr| data << fpr_map[fpr] }
    File.binwrite(File.join(hu_dir, hash), data)
  end

  # Empty policy file required by the OpenPGP WKD specification
  File.binwrite(policy_file, "")
  0
end

exit main(ARGV) if __FILE__ == $PROGRAM_NAME
