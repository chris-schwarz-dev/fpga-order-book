from collections import deque



class BookError(Exception):
    def __init__(self, kind):
        super().__init__(kind)
        self.kind = kind


class Order:
    def __init__(self, side, price, qty, seq):
        self.side = side
        self.price = price
        self.qty = qty
        self.seq = seq


class Level:
    def __init__(self):
        self.agg_qty = 0
        self.queue = deque()




class Book:
    def __init__(self, depth=5, strict = True):
        self.depth = depth
        self.strict = strict
        self.orders =  {}
        self.levels = {'B': {}, 'S': {}}
        self.errors = {}
        self.seq = 0


    def _fail(self, kind):
        if self.strict:
                raise BookError(kind)
        self.errors[kind] = self.errors.get(kind, 0) + 1
        return False


    def _insert(self, ref, side, price, qty):
        self.seq += 1
        self.orders[ref] = Order(side, price, qty, self.seq)
        lvl = self.levels[side].setdefault(price, Level())
        lvl.queue.append(ref)
        lvl.agg_qty += qty


    def _remove(self, ref):
        o  = self.orders.pop(ref)
        lvl = self.levels[o.side][o.price]
        lvl.queue.remove(ref)
        lvl.agg_qty -= o.qty
        if not lvl.queue:
            del self.levels[o.side][o.price]


    def add(self, ref, side, price, qty):
        if ref in self.orders:
            return self._fail('dup_ref')
        if side not in ('B', 'S') or price <= 0 or qty <= 0:
            return self._fail('bad_add')
        self._insert(ref, side, price, qty)
        return True


    def _reduce(self, ref, n, too_much_kind):
        if ref not in self.orders:
            return self._fail('unknown_ref')
        if n <= 0:
            return self._fail('bad_qty')
        o = self.orders[ref]
        if n > o.qty:
            return self._fail(too_much_kind)
        if n == o.qty:
            self._remove(ref)
        else:
            o.qty -= n
            self.levels[o.side][o.price].agg_qty -= n
        return True


    def execute(self, ref, n):
        return self._reduce(ref, n, 'overfill')


    def cancel(self, ref, n):
        return self._reduce(ref, n, 'overcancel')


    def delete(self, ref):
        if ref not in self.orders:
            return self._fail('unknown_ref')
        self._remove(ref)
        return True


    def replace(self, old, new, price, qty):
        if old not in self.orders:
            return self._fail('unknown_ref')
        if new in self.orders:
            return self._fail('dup_ref')
        if price <= 0 or qty <= 0:
            return self._fail('bad_add')
        side = self.orders[old].side
        self._remove(old)
        self._insert(new, side, price, qty)
        return True


    def best(self, side):
        lv = self.levels[side]
        if not lv:
            return None
        p = max(lv) if side == 'B' else min(lv)
        return (p, lv[p].agg_qty)


    def queue(self, side, price):
        lvl = self.levels[side].get(price)
        if lvl is None:
            return []
        return list(lvl.queue)


    def dump(self):
        lines = []
        for side, highest_first in (('B', True), ('S', False)):
            prices = sorted(self.levels[side], reverse=highest_first)[:self.depth]
            for p in prices:
                lvl = self.levels[side][p]
                lines.append(f"{side} {p} {lvl.agg_qty} {len(lvl.queue)}")
        return "\n".join(lines)


    def check(self):
        seen = set()
        for side in ('B', 'S'):
            for price, lvl in self.levels[side].items():
                if not lvl.queue:
                    raise BookError('invariant')
                total = 0
                last_seq = 0
                for ref in lvl.queue:
                    o = self.orders.get(ref)
                    if o is None or o.side != side or o.price != price or o.qty <= 0:
                        raise BookError('invariant')
                    if ref in seen or o.seq <= last_seq:
                        raise BookError('invariant')
                    seen.add(ref)
                    total += o.qty
                    last_seq = o.seq
                if total != lvl.agg_qty:
                    raise BookError('invariant')
        if seen != set(self.orders):
            raise BookError('invariant')






