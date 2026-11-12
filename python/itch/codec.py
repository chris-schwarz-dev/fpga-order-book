
HEADER_LEN = 11
LENGTHS = {'A':36, 'F':40, 'E':31, 'C':36, 'X':23, 'D':19, 'U':35}

class Msg:
    def __init__(self, locate = 0, tracking=0, ts=0):
            self.locate = locate
            self.tracking = tracking
            self.ts = ts

    def __eq__(self, other):
          return type(self) is type(other) and self.__dict__ == other.__dict__

    def __repr__(self):
          return f"{type(self).__name__}({self.__dict__})"


class AddOrder(Msg):
      TYPE = 'A'
      def __init__(self, *, ref, side, shares, stock, price, **hdr):
            super().__init__(**hdr)
            self.ref = ref
            self.side = side
            self.shares= shares
            self.stock =stock
            self.price = price

class AddOrderMPID(AddOrder):
      TYPE='F'
      def __init__(self, *, attribution, **kw):
            super().__init__(**kw)
            self.attribution = attribution

class OrderExecuted(Msg):
      TYPE = 'E'
      def __init__(self, *, ref, shares, match, **hdr):
            super().__init__(**hdr)
            self.ref = ref
            self.shares = shares
            self.match = match

class OrderExecutedWithPrice(OrderExecuted):
      TYPE = 'C'
      def __init__(self, *, printable, price, **kw):
            super().__init__(**kw)
            self.printable = printable
            self.price = price

class OrderCancel(Msg):
      TYPE = 'X'
      def __init__(self, *, ref, shares, **hdr):
            super().__init__(**hdr)
            self.ref = ref
            self.shares = shares

class OrderDelete(Msg):
      TYPE = 'D'
      def __init__(self, *, ref, **hdr):
            super().__init__(**hdr)
            self.ref = ref

class OrderReplace(Msg):
      TYPE = 'U' 
      def __init__(self, *, old_ref, new_ref, shares, price, **hdr):
            super().__init__(**hdr)
            self.old_ref = old_ref
            self.new_ref = new_ref
            self.shares = shares
            self.price = price

def _u(v, n):
      if type(v) is not int:
            raise ValueError("expected int, but got {0}".format(type(v)))
      if v < 0 or v >=2 ** (8*n):
            raise ValueError("{} does not fit in {} bytes".format(v, n))
      return v.to_bytes(n, 'big')

def _alpha(s, n):
      if type(s) is not str:
            raise ValueError("not a string")
      if not s.isascii():
            raise ValueError("non-ASCII")
      if len(s) > n:                      
            raise ValueError("too long")
      if s != s.rstrip(' '):   
            raise ValueError("trailing space")
      return s.ljust(n, ' ').encode('ascii')

def _side(c):                      
    if c not in ('B', 'S'):             
      raise ValueError("side must be 'B' or 'S'")
    return c.encode('ascii')

def _get_u(buf, off, n):           
    return int.from_bytes(buf[off : off + n], 'big')


def _get_alpha(buf, off, n):      
    raw = buf[off : off + n]
    try:
          text = raw.decode('ascii')
    except UnicodeDecodeError:
          raise ValueError("non-ASCII alpha field")
    return text.rstrip(' ')


def encode(m):
      t= getattr(m, 'TYPE', None)
      if t not in LENGTHS:
            raise ValueError("not an encodable message")
      out = bytearray()

      out += t.encode('ascii')
      out += _u(m.locate, 2)
      out += _u(m.tracking, 2)
      out += _u(m.ts, 6)

      if t=='A' or t == 'F':
            out += _u(m.ref, 8)
            out += _side(m.side)
            out += _u(m.shares, 4)
            out += _alpha(m.stock, 8)
            out += _u(m.price, 4)
            if t == 'F':
                  out += _alpha(m.attribution, 4)

      elif t == 'E' or t=='C':
            out += _u(m.ref, 8)
            out += _u(m.shares, 4)
            out += _u(m.match, 8)
            if t == 'C':
                  if type(m.printable) is not bool:
                        raise ValueError("should be bool")

                  out += b'Y' if m.printable else b'N'
                  out += _u(m.price, 4)

      elif t== 'X':
            out += _u(m.ref, 8)
            out += _u(m.shares, 4)

      elif t == 'D':
            out += _u(m.ref, 8)

      elif t == 'U':
            out += _u(m.old_ref, 8)
            out += _u(m.new_ref, 8)
            out += _u(m.shares, 4)
            out += _u(m.price, 4)

      assert len(out) == LENGTHS[t]
      return bytes(out)





def decode(buf):
    buf = bytes(buf)                           

    if len(buf) == 0:
        raise ValueError("empty buffer")

    t = chr(buf[0])                            
    if t not in LENGTHS:
        raise ValueError("unknown type {}".format(t))
    if len(buf) != LENGTHS[t]:
        raise ValueError("type {}: length {}, expected {}".format(t, len(buf), LENGTHS[t]))
    hdr = dict(locate   = _get_u(buf, 1, 2),
               tracking = _get_u(buf, 3, 2),
               ts       = _get_u(buf, 5, 6))


    if t == 'A' or t == 'F':
        side = chr(buf[19])
        if side not in ('B', 'S'):
            raise ValueError("bad side")
        body = dict(ref    = _get_u(buf, 11, 8),
                    side   = side,
                    shares = _get_u(buf, 20, 4),
                    stock  = _get_alpha(buf, 24, 8),
                    price  = _get_u(buf, 32, 4))
        if t == 'A':
            return AddOrder(**hdr, **body)
        return AddOrderMPID(**hdr, **body, attribution = _get_alpha(buf, 36, 4))

    if t == 'E':
        return OrderExecuted(**hdr, ref    = _get_u(buf, 11, 8),
                                    shares = _get_u(buf, 19, 4),
                                    match  = _get_u(buf, 23, 8))

    if t == 'C':
        p = chr(buf[31])
        if p not in ('Y', 'N'):
            raise ValueError("bad printable")
        return OrderExecutedWithPrice(**hdr, ref       = _get_u(buf, 11, 8),
                                             shares    = _get_u(buf, 19, 4),
                                             match     = _get_u(buf, 23, 8),
                                             printable = (p == 'Y'),
                                             price     = _get_u(buf, 32, 4))

    if t == 'X':
        return OrderCancel(**hdr, ref = _get_u(buf, 11, 8), shares = _get_u(buf, 19, 4))

    if t == 'D':
        return OrderDelete(**hdr, ref = _get_u(buf, 11, 8))
    return OrderReplace(**hdr, old_ref = _get_u(buf, 11, 8),
                               new_ref = _get_u(buf, 19, 8),
                               shares  = _get_u(buf, 27, 4),
                               price   = _get_u(buf, 31, 4))



def frame(msg_bytes):
      n= len(msg_bytes)
      if n> 0xFFFF:
           raise ValueError("message too  long")
      return n.to_bytes(2, 'big') + bytes(msg_bytes)


def iter_frames(stream):
      while True:
            hdr = stream.read(2)
            if len(hdr)==0:
                  return
            if len(hdr)==1:
                 raise ValueError("truncated length field")
            n = int.from_bytes(hdr, 'big')
            body = stream.read(n)
            if len(body) <n:
                 raise ValueError("truncated message: want {}, got {}".format(n, len(body)))
            yield body





    












