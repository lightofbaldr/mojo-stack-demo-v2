"""
Mímir — public vector-lookup feature for the Yggdrasil demo stack.

Loads a flat fp32 word-vector corpus (GloVe top-100K, 300-d) + a words list,
L2-normalizes in place, and serves SIMD cosine nearest-neighbor lookup. Public
data only; this is the renamed dense-vector engine (no MojoMem/SAE/Nomos here).

Also exposes MimirCorpus: document-level embedding store backed by a
TurboQuant 4-bit .tq bundle plus row-aligned doc_ids and an offset/length
slice into a fully-resident texts blob. Decode-once-on-load strategy: the
.tq is materialized to fp32 + L2-normalized at __init__, after which the
same SIMD-16 cosine path used by MimirIndex serves vector search.
"""
from std.collections import Dict
from std.pathlib import Path
from std.math import sqrt
from std.memory import UnsafePointer


def _dot_simd16(a: UnsafePointer[Float32, _], b: UnsafePointer[Float32, _], n: Int) -> Float32:
    var acc = SIMD[DType.float32, 16](0)
    var i = 0
    while i + 16 <= n:
        acc += (a + i).load[width=16]() * (b + i).load[width=16]()
        i += 16
    var s: Float32 = acc.reduce_add()
    while i < n:
        s += a[i] * b[i]
        i += 1
    return s


struct MimirIndex(Copyable, Movable):
    var data: List[UInt8]
    var words: List[String]
    var widx: Dict[String, Int]
    var n: Int
    var d: Int

    def __init__(out self):
        """Zero-arg sentinel constructor — used when GloVe bundle absent."""
        self.d = 0
        self.n = 0
        self.data = List[UInt8]()
        self.words = List[String]()
        self.widx = Dict[String, Int]()

    def __init__(out self, bin_path: String, words_path: String, d: Int) raises:
        self.d = d
        self.data = Path(bin_path).read_bytes()
        self.n = len(self.data) // (d * 4)
        var wtext = String(unsafe_from_utf8=Path(words_path).read_bytes()[:])
        self.words = List[String]()
        var _wp = wtext.split("\n")
        for _i in range(len(_wp)):
            self.words.append(String(_wp[_i]))
        self.widx = Dict[String, Int]()
        for i in range(len(self.words)):
            self.widx[self.words[i]] = i
        var v = self.data.unsafe_ptr().bitcast[Float32]()
        for i in range(self.n):
            var base = v + i * d
            var ss: Float32 = 0
            for j in range(d):
                ss += base[j] * base[j]
            var inv = 1.0 / (sqrt(ss) + 1e-9)
            for j in range(d):
                base[j] *= inv

    def contains(self, word: String) raises -> Bool:
        return self.widx.__contains__(word)

    def search(self, qword: String, k: Int, mut out_idx: List[Int], mut out_score: List[Float32]) raises:
        if k <= 0:
            return
        if not self.widx.__contains__(qword):
            return
        var qi = self.widx[qword]
        var v = self.data.unsafe_ptr().bitcast[Float32]()
        var q = v + qi * self.d
        var best_idx = List[Int]()
        var best_val = List[Float32]()
        for _ in range(k):
            best_idx.append(-1); best_val.append(-2.0)
        for i in range(self.n):
            if i == qi:
                continue
            var sim = _dot_simd16(q, v + i * self.d, self.d)
            if sim <= best_val[k - 1]:
                continue
            var pos = k - 1
            while pos > 0 and sim > best_val[pos - 1]:
                best_val[pos] = best_val[pos - 1]
                best_idx[pos] = best_idx[pos - 1]
                pos -= 1
            best_val[pos] = sim
            best_idx[pos] = i
        for r in range(k):
            if best_idx[r] >= 0:
                out_idx.append(best_idx[r])
                out_score.append(best_val[r])


# ---------------------------------------------------------------------------
# MimirCorpus — document-level TurboQuant 4-bit store with text payload.
#
# Bundle layout:
#   <tq_path>          TurboQuant 4-bit blob:
#                        magic   "TQNT"               (4 bytes)
#                        version u32 @ 4   (= 1)
#                        rows    u32 @ 8
#                        cols    u32 @ 12
#                        bits    u8  @ 16  (must be 4)
#                        pad     3B  @ 17..19
#                        seed    u64 @ 20..27
#                        centroids  2**bits  x f32
#                        norms      rows     x f32
#                        codes      packed (rows*cols/2 bytes, planar nibbles)
#   <doc_ids_path>     newline-separated doc identifiers, len == rows.
#   <texts_blob_path>  raw UTF-8 payload, fully resident.
#   <text_offsets_path> packed (u64 offset, u64 length) pairs, one per row.
#
# Synchronous-load contract: main() constructs MimirCorpus BEFORE the HTTP
# server accepts connections. There is no async-load path.
# ---------------------------------------------------------------------------


def _u32_le(buf: UnsafePointer[UInt8, _], off: Int) -> Int:
    var b0 = Int(buf[off])
    var b1 = Int(buf[off + 1])
    var b2 = Int(buf[off + 2])
    var b3 = Int(buf[off + 3])
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)


def _u64_le(buf: UnsafePointer[UInt8, _], off: Int) -> Int:
    # Returns the value as a signed Int. Files >2^63 bytes (~9 EB) would wrap
    # negative; callers must validate via `if v < 0: raise` before use.
    var lo = _u32_le(buf, off)
    var hi = _u32_le(buf, off + 4)
    return lo | (hi << 32)


struct MimirCorpus(Copyable, Movable):
    var vecs: List[UInt8]
    var doc_ids: List[String]
    var id_to_row: Dict[String, Int]
    var texts: List[UInt8]
    var text_offsets: List[Int]
    var text_lengths: List[Int]
    var n_rows: Int
    var d_dim: Int

    # Zero-arg sentinel constructor: n()==0, d()==0, backend_name()=="none".
    # Used by main() when bundle files are absent so DemoApp can still own
    # a destructible value.
    def __init__(out self) raises:
        self.vecs = List[UInt8]()
        self.doc_ids = List[String]()
        self.id_to_row = Dict[String, Int]()
        self.texts = List[UInt8]()
        self.text_offsets = List[Int]()
        self.text_lengths = List[Int]()
        self.n_rows = 0
        self.d_dim = 0

    def __init__(
        out self,
        tq_path: String,
        doc_ids_path: String,
        texts_blob_path: String,
        text_offsets_path: String,
    ) raises:
        # 1. Load + decode the .tq bundle to fp32.
        var tq_bytes = Path(tq_path).read_bytes()
        var tq_ptr = tq_bytes.unsafe_ptr()
        if len(tq_bytes) < 28:
            raise Error("MimirCorpus: .tq too short for header")
        if not (
            tq_bytes[0] == UInt8(0x54)
            and tq_bytes[1] == UInt8(0x51)
            and tq_bytes[2] == UInt8(0x4E)
            and tq_bytes[3] == UInt8(0x54)
        ):
            raise Error("MimirCorpus: .tq bad magic (expected TQNT)")
        # version@4 rows@8 cols@12 bits@16 pad@17..19 seed@20..27
        var version = _u32_le(tq_ptr, 4)
        var rows = _u32_le(tq_ptr, 8)
        var cols = _u32_le(tq_ptr, 12)
        var bits = Int(tq_bytes[16])
        var seed = _u64_le(tq_ptr, 20)
        if version != 1:
            raise Error("MimirCorpus: .tq unsupported version")
        if bits != 4:
            raise Error("MimirCorpus: .tq bits must be 4 for MimirCorpus")
        if rows <= 0:
            raise Error("MimirCorpus: .tq rows must be positive")
        if cols <= 0:
            raise Error("MimirCorpus: .tq cols must be positive")
        if (cols & 1) != 0:
            raise Error("MimirCorpus: .tq cols must be even for 4-bit pack")
        _ = seed

        self.d_dim = cols

        var header_sz = 28
        var n_cents = 1 << bits
        var cents_sz = n_cents * 4
        var norms_sz = rows * 4
        var half = cols // 2
        var codes_sz = rows * half
        var expected = header_sz + cents_sz + norms_sz + codes_sz
        if len(tq_bytes) < expected:
            raise Error("MimirCorpus: .tq truncated body")

        var cents_off = header_sz
        var norms_off = cents_off + cents_sz
        var codes_off = norms_off + norms_sz

        var cents_ptr = (tq_ptr + cents_off).bitcast[Float32]()
        var norms_ptr = (tq_ptr + norms_off).bitcast[Float32]()
        var codes_ptr = tq_ptr + codes_off

        # Rotation sidecar — the Mojo decoder cannot replicate NumPy's seeded
        # QR rotation, so the encoder serializes R alongside the .tq as
        # <tq_path>.R. Layout: magic "TQRT" + version u32 + d u32 + seed u64
        # + R as float32 row-major (d*d*4 bytes). Without this matrix the
        # decoded vectors stay in the rotated frame and queries collapse to
        # the noise floor — see tq_decoder_bug_diagnostic.py.
        var rot_path = tq_path + String(".R")
        var rot_bytes = Path(rot_path).read_bytes()
        var rot_ptr = rot_bytes.unsafe_ptr()
        var rot_header_sz = 4 + 4 + 4 + 8
        if len(rot_bytes) < rot_header_sz:
            raise Error("MimirCorpus: .tq.R rotation sidecar missing or too short — re-encode the corpus with the patched tq_codec.py")
        if not (
            rot_bytes[0] == UInt8(0x54)
            and rot_bytes[1] == UInt8(0x51)
            and rot_bytes[2] == UInt8(0x52)
            and rot_bytes[3] == UInt8(0x54)
        ):
            raise Error("MimirCorpus: .tq.R bad magic (expected TQRT)")
        var rot_version = _u32_le(rot_ptr, 4)
        var rot_d = _u32_le(rot_ptr, 8)
        if rot_version != 1:
            raise Error("MimirCorpus: .tq.R unsupported version")
        if rot_d != cols:
            raise Error("MimirCorpus: .tq.R dimension mismatch vs .tq cols")
        var rot_expected = rot_header_sz + cols * cols * 4
        if len(rot_bytes) < rot_expected:
            raise Error("MimirCorpus: .tq.R truncated body")
        var R_ptr = (rot_ptr + rot_header_sz).bitcast[Float32]()

        var vec_bytes_total = rows * cols * 4
        self.vecs = List[UInt8]()
        self.vecs.resize(vec_bytes_total, UInt8(0))
        # DO NOT resize self.vecs after this point; vptr would dangle.
        var vptr = self.vecs.unsafe_ptr().bitcast[Float32]()

        # Per-row scratch for the rotation step. Sized to one row (d floats).
        var scratch = List[UInt8]()
        scratch.resize(cols * 4, UInt8(0))
        var scratch_ptr = scratch.unsafe_ptr().bitcast[Float32]()

        for r in range(rows):
            var row_norm = norms_ptr[r]
            var row_codes_base = codes_ptr + r * half
            var row_out_base = vptr + r * cols

            # Stage 1 — dequant via centroid lookup, INTERLEAVED nibble layout.
            # Python encoder pack:  byte[b] = codes[2b] | (codes[2b+1] << 4),
            # so the low nibble holds the EVEN-indexed code and the high nibble
            # holds the ODD-indexed code. Previous version incorrectly wrote
            # lo to row[b] and hi to row[b+half] (planar halves) — see
            # tq_decoder_bug_diagnostic.py.
            for b in range(half):
                var byte = row_codes_base[b]
                var lo = Int(byte) & 0x0F
                var hi = (Int(byte) >> 4) & 0x0F
                scratch_ptr[2 * b]     = cents_ptr[lo]
                scratch_ptr[2 * b + 1] = cents_ptr[hi]

            # Stage 2 — unit-normalize the rotated-frame vector (matches the
            # Python decompress() step: `rc = rc / ||rc||` before rotating back).
            var sq: Float32 = 0
            for j in range(cols):
                sq += scratch_ptr[j] * scratch_ptr[j]
            var inv = 1.0 / (sqrt(sq) + 1e-9)
            for j in range(cols):
                scratch_ptr[j] *= inv

            # Stage 3 — apply R.T to return to the original frame:
            #   out[j] = sum_k scratch[k] * R.T[k, j] = sum_k scratch[k] * R[j, k]
            # Since R is stored row-major, R[j, :] is a contiguous run we can
            # dot against the scratch vector with the existing SIMD-16 kernel.
            for j in range(cols):
                row_out_base[j] = _dot_simd16(scratch_ptr, R_ptr + j * cols, cols)

            # Stage 4 — restore the per-row magnitude.
            for j in range(cols):
                row_out_base[j] *= row_norm

        # Stage 5 — L2-normalize each row so downstream cosine search can use
        # a plain dot product. Final norms are noisy due to 4-bit quantization,
        # so this also drops the explicit magnitude — that's a deliberate
        # choice for the cosine-search use case.
        for r in range(rows):
            var base = vptr + r * cols
            var ss: Float32 = 0
            for j in range(cols):
                ss += base[j] * base[j]
            var inv2 = 1.0 / (sqrt(ss) + 1e-9)
            for j in range(cols):
                base[j] *= inv2

        self.n_rows = rows

        # 2. Load row-aligned doc_ids with CRLF tolerance + dup detection.
        var ids_text = String(unsafe_from_utf8=Path(doc_ids_path).read_bytes()[:])
        self.doc_ids = List[String]()
        var _ids = ids_text.split("\n")
        var _last = len(_ids) - 1
        for i in range(len(_ids)):
            var s = String(_ids[i])
            if s.endswith("\r"):
                s = String(s.removesuffix("\r"))
            if s.byte_length() == 0:
                if i == _last:
                    continue
                raise Error("MimirCorpus: doc_ids contains empty mid-file line")
            self.doc_ids.append(s)
        if len(self.doc_ids) != rows:
            raise Error("MimirCorpus: doc_ids count != tq rows")
        self.id_to_row = Dict[String, Int]()
        for i in range(len(self.doc_ids)):
            if self.id_to_row.__contains__(self.doc_ids[i]):
                raise Error("MimirCorpus: duplicate doc_id in bundle")
            self.id_to_row[self.doc_ids[i]] = i

        # 3. Load texts blob + (offset, length) table.
        self.texts = Path(texts_blob_path).read_bytes()
        var blob_len = len(self.texts)

        var off_bytes = Path(text_offsets_path).read_bytes()
        var pair_sz = 16  # u64 offset + u64 length
        if len(off_bytes) < rows * pair_sz:
            raise Error("MimirCorpus: text_offsets too short for rows")
        var off_ptr = off_bytes.unsafe_ptr()
        self.text_offsets = List[Int]()
        self.text_lengths = List[Int]()
        for r in range(rows):
            var base = r * pair_sz
            var o = _u64_le(off_ptr, base)
            var l = _u64_le(off_ptr, base + 8)
            if o < 0 or l < 0:
                raise Error("MimirCorpus: text_offsets value > 2^63 (corrupt)")
            if o > blob_len:
                raise Error("MimirCorpus: text offset past end of texts blob")
            var end_chk = o + l
            if end_chk < o:
                raise Error("MimirCorpus: text offset+length overflow")
            self.text_offsets.append(o)
            self.text_lengths.append(l)

    def n(self) -> Int:
        return self.n_rows

    def d(self) -> Int:
        return self.d_dim

    def backend_name(self) -> String:
        if self.n_rows == 0:
            return String("none")
        return String("turboquant4_decoded_fp32")

    def doc_id_at(self, row: Int) raises -> String:
        if row < 0 or row >= self.n_rows:
            raise Error("MimirCorpus.doc_id_at: row out of range")
        return self.doc_ids[row]

    def text_at(self, row: Int, max_bytes: Int) raises -> String:
        if row < 0 or row >= self.n_rows:
            raise Error("MimirCorpus.text_at: row out of range")
        var off = self.text_offsets[row]
        var ln = self.text_lengths[row]
        var blob_len = len(self.texts)
        if off < 0 or off > blob_len:
            raise Error("MimirCorpus.text_at: offset out of range")
        var end = off + ln
        if end < off:
            raise Error("MimirCorpus.text_at: offset+length overflow")
        if end > blob_len:
            end = blob_len
        var take = end - off
        if take < 0:
            take = 0
        if max_bytes > 0 and take > max_bytes:
            take = max_bytes
        # Walk back to a UTF-8 boundary so JSON serialization downstream
        # doesn't see a mid-codepoint cut. Continuation bytes: top two bits == 10.
        if take > 0 and take < (end - off):
            while take > 0:
                var b = Int(self.texts[off + take])
                if (b & 0xC0) != 0x80:
                    break
                take -= 1
        var slice = self.texts[off:off + take]
        return String(unsafe_from_utf8=slice)

    # NOTE: route layer must validate len(body.embedding) == self.d() and
    # return 400 on mismatch — this struct trusts the caller.
    def search_by_vector(
        self,
        q: UnsafePointer[Float32, _],
        k: Int,
        mut out_idx: List[Int],
        mut out_score: List[Float32],
    ) raises:
        if k <= 0:
            return
        if self.n_rows == 0:
            return
        var d_ = self.d_dim
        var qbytes = List[UInt8]()
        qbytes.resize(d_ * 4, UInt8(0))
        var qn = qbytes.unsafe_ptr().bitcast[Float32]()
        var ss: Float32 = 0
        for j in range(d_):
            qn[j] = q[j]
            ss += q[j] * q[j]
        var inv = 1.0 / (sqrt(ss) + 1e-9)
        for j in range(d_):
            qn[j] *= inv

        var v = self.vecs.unsafe_ptr().bitcast[Float32]()
        var best_idx = List[Int]()
        var best_val = List[Float32]()
        for _ in range(k):
            best_idx.append(-1)
            best_val.append(-2.0)

        for i in range(self.n_rows):
            var sim = _dot_simd16(qn, v + i * d_, d_)
            if sim <= best_val[k - 1]:
                continue
            var pos = k - 1
            while pos > 0 and sim > best_val[pos - 1]:
                best_val[pos] = best_val[pos - 1]
                best_idx[pos] = best_idx[pos - 1]
                pos -= 1
            best_val[pos] = sim
            best_idx[pos] = i

        for r in range(k):
            if best_idx[r] >= 0:
                out_idx.append(best_idx[r])
                out_score.append(best_val[r])

    # Bulk text lookup by doc_id. Returns a flat list of [id0, txt0, id1, txt1, ...].
    # Not-found ids are silently skipped.
    def bulk_text_by_doc_ids(
        self,
        ids: List[String],
        max_bytes: Int,
        mut out_pairs: List[String],
    ) raises:
        for i in range(len(ids)):
            var did = ids[i]
            if not self.id_to_row.__contains__(did):
                continue
            var row = self.id_to_row[did]
            var txt = self.text_at(row, max_bytes)
            out_pairs.append(did.copy())
            out_pairs.append(txt^)
