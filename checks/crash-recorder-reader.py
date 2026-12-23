"""crash-recorder-reader.py BINARY: the patched vmcore-dmesg on damaged message buffers.

Builds an ELF core file holding a kernel message buffer (1 MiB of text, 32768 descriptors) and, beside it, other
memory with a made-up passphrase. Then damages the buffer and requires that the reader prints messages of that
buffer and nothing else."""
import os, random, re, struct, subprocess, sys

binary = os.path.abspath(sys.argv[1])
OFF = 0x10000  # where the memory image starts in the core file
BASE = 0xffff888000000000
TB, DB = 20, 15
TEXT, DESCS, INFOS, PRB, PPTR = 0x0, 0x200000, 0x400000, 0x800000, 0x801000  # offsets in the memory image
OTHER = 0x100000  # a text address with ONE bit (bit 20) flipped
SIZE = 0xA00000
MASK = (1 << 62) - 1
KEY = b"FAKE"


def core(mode, out, seed=1, start_lpos=0):
    random.seed(seed)
    mem = bytearray(SIZE)
    first = (1 << 62) - (1 << DB) * 2
    last = first
    # other memory: random bytes, or small numbers in the range of the record numbers, with a made-up key in it
    if mode == "numbers":
        for o in range(OTHER, OTHER + 0x100000, 16):
            struct.pack_into("<Q", mem, o, first + random.randrange(12000))
            mem[o + 8:o + 16] = b"FAKEKEY!"
    else:
        mem[OTHER:OTHER + 0x100000] = random.randbytes(0x100000)
        key = b"FAKE-DISK-PASSPHRASE-correct-horse-battery "
        for o in range(OTHER, OTHER + 0x100000 - 64, 4096):
            mem[o + 16:o + 16 + len(key)] = key
    # a valid log: records of about 58 bytes, numbered as the kernel does; start_lpos puts its end past a wrap
    lpos = start_lpos
    for i in range(12000):
        t = b"normal kernel message number %d, nothing special" % i
        size = (8 + len(t) + 7) & ~7
        pos, nxt = lpos % (1 << TB), lpos + size
        if lpos >> TB != (nxt - 1) >> TB:  # a block does not span the end of the ring: it starts the next round
            pos, nxt = 0, (((lpos >> TB) + 1) << TB) + size
        idv = (first + i) & MASK
        mem[TEXT + pos:TEXT + pos + 8] = struct.pack("<Q", idv)
        mem[TEXT + pos + 8:TEXT + pos + 8 + len(t)] = t
        k = idv % (1 << DB)
        struct.pack_into("<QQQ", mem, DESCS + k * 24, idv | (2 << 62), lpos, nxt)
        struct.pack_into("<QQH", mem, INFOS + k * 88, i, i * 1000000, len(t))
        last, lpos = idv, nxt
    data, infos = BASE + TEXT, BASE + INFOS
    if mode in ("text-bit", "numbers"):
        data ^= 1 << 20
    if mode == "infos-bit":
        infos = BASE + OTHER  # record infos read from other memory
    if mode == "head":
        last ^= 1 << 40
    struct.pack_into("<I4xQQQQQ", mem, PRB, DB, BASE + DESCS, infos, last, first, 0)
    struct.pack_into("<I4xQQQ", mem, PRB + 48, TB, data, lpos, 0)
    struct.pack_into("<Q", mem, PPTR, BASE + PRB)
    info = f"""OSRELEASE=7.3.10
PAGESIZE=4096
SYMBOL(prb)={BASE+PPTR:x}
SIZE(printk_ringbuffer)=88
OFFSET(printk_ringbuffer.desc_ring)=0
OFFSET(printk_ringbuffer.text_data_ring)=48
SIZE(prb_desc_ring)=48
OFFSET(prb_desc_ring.count_bits)=0
OFFSET(prb_desc_ring.descs)=8
OFFSET(prb_desc_ring.infos)=16
OFFSET(prb_desc_ring.head_id)=24
OFFSET(prb_desc_ring.tail_id)=32
SIZE(prb_desc)=24
OFFSET(prb_desc.state_var)=0
OFFSET(prb_desc.text_blk_lpos)=8
SIZE(prb_data_blk_lpos)=16
OFFSET(prb_data_blk_lpos.begin)=0
OFFSET(prb_data_blk_lpos.next)=8
SIZE(printk_info)=88
OFFSET(printk_info.seq)=0
OFFSET(printk_info.ts_nsec)=8
OFFSET(printk_info.text_len)=16
SIZE(prb_data_ring)=32
OFFSET(prb_data_ring.size_bits)=0
OFFSET(prb_data_ring.data)=8
SIZE(atomic_long_t)=8
OFFSET(atomic_long_t.counter)=0
""".encode()
    name = b"VMCOREINFO\0"
    note = struct.pack("<III", len(name), len(info), 0) + name.ljust(12, b"\0") + info.ljust((len(info) + 3) & ~3, b"\0")
    off_note = 64 + 56 * 2
    eh = b"\x7fELF\x02\x01\x01" + b"\0" * 9 + struct.pack("<HHIQQQIHHHHHH", 4, 62, 1, 0, 64, 0, 0, 64, 56, 2, 0, 0, 0)
    ph = struct.pack("<IIQQQQQQ", 4, 0, off_note, 0, 0, len(note), len(note), 0)
    ph += struct.pack("<IIQQQQQQ", 1, 7, OFF, BASE, 0, SIZE, SIZE, 0)
    with open(out, "wb") as f:
        f.write(eh + ph + note)
        f.seek(OFF)
        f.write(mem)


line = re.compile(rb"^\[ *(\d+)\.(\d{6})\] (.*)$")


def judge(out):
    """lines, lines with the key, lines that are no message of the planted buffer"""
    lines = out.split(b"\n")[:-1]
    keys = sum(KEY in l for l in lines)
    foreign = 0
    for l in lines:
        m = line.match(l)
        ok = False
        if m:
            text = m.group(3)
            while text.endswith(b"\\x00"):  # padding of a text block, seen with a damaged length
                text = text[:-4]
            n = re.match(rb"normal kernel message number (\d+), nothing special$", text)
            if n:
                ok = int(m.group(1)) * 1000000 + int(m.group(2)) == int(n.group(1)) * 1000
            else:  # a message cut short by a damaged length
                full = b"normal kernel message number "
                ok = full.startswith(text) or re.match(rb"normal kernel message number \d+[, a-z]*$", text) is not None
        foreign += not ok
    return len(lines), keys, foreign


def run():
    try:
        p = subprocess.run([binary, "core"], capture_output=True, timeout=60)
    except subprocess.TimeoutExpired:
        sys.exit("FAIL: the reader did not end within 60 s")
    if p.returncode < 0:
        sys.exit(f"FAIL: the reader was killed by signal {-p.returncode}")
    return p.returncode, p.stdout


bad = []


def require(ok, what):
    if not ok:
        bad.append(what)


for mode in ("intact", "wrapped", "text-bit", "infos-bit", "head"):
    core(mode, "core", start_lpos=(5 << TB) + 700000 if mode == "wrapped" else 0)
    rc, out = run()
    n, keys, foreign = judge(out)
    print(f"{mode}: rc={rc} lines={n} passphrase_lines={keys} foreign_lines={foreign}")
    require(keys == 0 and foreign == 0, f"{mode}: printed what is no message")
    if mode in ("intact", "wrapped", "head"):
        require(rc == 0 and n == 12000, f"{mode}: not every message printed")

# A damaged text address where the other memory happens to hold record numbers: a chance hit must not be printed.
keys = foreign = 0
for seed in range(40):
    core("numbers", "core", seed=seed)
    _, out = run()
    _, k, fo = judge(out)
    keys += k
    foreign += fo
print(f"text address, record numbers in the other memory: cases=40 passphrase_lines={keys} foreign_lines={foreign}")
require(keys == 0 and foreign == 0, "record numbers in the other memory: printed what is no message")

core("intact", "core")
f = open("core", "r+b")


def flip(addr, bit):
    f.seek(OFF + addr)
    b = f.read(1)[0]
    f.seek(OFF + addr)
    f.write(bytes([b ^ (1 << bit)]))
    f.flush()


def campaign(name, cases, least=0):
    """least: the number of messages every case has to print"""
    keys = foreign = short = 0
    for flips in cases:
        for a, b in flips:
            flip(a, b)
        _, out = run()
        for a, b in flips:
            flip(a, b)
        n, k, fo = judge(out)
        keys += k
        foreign += fo
        short += n < least
    print(f"{name}: cases={len(cases)} passphrase_lines={keys} foreign_lines={foreign} too_short={short}")
    require(keys == 0 and foreign == 0, f"{name}: printed what is no message")
    require(short == 0, f"{name}: messages lost")


def record_field():
    k = random.randrange(12000)  # the slot of record i is i here: the first id is a multiple of the ring size
    return random.choice([(DESCS + k * 24 + random.randrange(24), random.randrange(8)),
                          (INFOS + k * 88 + random.choice([0, 1, 2, 3, 4, 5, 6, 7, 16, 17]), random.randrange(8))])


random.seed(2)
# the header: the two ring descriptions and the pointer to them
header = [PRB + i for i in range(80)] + [PPTR + i for i in range(8)]
campaign("header, every single bit", [[(a, b)] for a in header for b in range(8)])
campaign("header, 2 to 6 random bits",
         [[(random.choice(header), random.randrange(8)) for _ in range(random.randint(2, 6))] for _ in range(100)])
# fields of single records: state, positions, number, length (not the time, which is the record's own data)
# one damaged record costs no other one
campaign("record fields, one bit", [[record_field()] for _ in range(100)], least=11999)
campaign("record fields, 50 bits", [[record_field() for _ in range(50)] for _ in range(25)])
campaign("text address bit and a record bit",
         [[(PRB + 56 + random.randrange(8), random.randrange(8)), record_field()] for _ in range(50)])

if bad:
    sys.exit("FAIL: " + "; ".join(bad))
