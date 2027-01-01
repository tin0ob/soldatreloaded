package nettrace

import "core:reflect"
import "core:sync"

import "../game"
import "../network"

// Before clients and a server run in one program on threads of their own (tests/netlab,
// apps/netplay). The wire makes a word's table when the first of its kind goes, into a map
// the program shares, which threads can't do at once: one of each is written here first.
words_ready :: proc() {
	@(static) once: sync.Once
	sync.once_do(&once, words_tables_make)
}

@(private = "file")
words_tables_make :: proc() {
	buf: [network.MTU]u8
	write :: proc(buf: []u8, word: game.Word) {
		b := network.buffer_writer(buf)
		seq := u32(1)
		item := network.Stamped{word = word}
		network.net_stamped(&b, &seq, &item)
	}
	for kind in reflect.type_info_base(type_info_of(game.Word)).variant.(reflect.Type_Info_Union).variants {
		word: game.Word
		if kind.id != game.Ruling {
			reflect.set_union_variant_typeid(word, kind.id)
			write(buf[:], word)
			continue
		}
		for ruled in reflect.type_info_base(kind).variant.(reflect.Type_Info_Union).variants {
			ruling: game.Ruling
			reflect.set_union_variant_typeid(ruling, ruled.id)
			write(buf[:], ruling)
		}
	}
}
