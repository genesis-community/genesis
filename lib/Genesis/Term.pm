package Genesis::Term;

use v5.20;
use warnings;
use feature 'state';
no warnings 'utf8';
use utf8;

use Genesis::State;
$Genesis::RC = $Genesis::RC;  # Suppress "used only once" warning

use Data::Dumper;
use File::Basename qw/basename dirname/;
use File::Find ();
use IO::Socket;
use Scalar::Util ();

use base 'Exporter';
our @EXPORT = qw/
	terminal_width
	terminal_height
	terminal_colors
	wrap fix_wrap
	plain_error
	colored_block
	in_controlling_terminal
	get_io_target
	csprintf csize
	bullet checkbox
	decolorize
	boxify boxed
	build_markdown_table
	tableify
	process_markdown_block
	render_markdown
	elipses
	string_to_hex
	set_stdin
	reset_stdin
	$ansi_reset_line
	$ansi_clear_to_eol
	$ansi_cursor_up
	$ansi_cursor_down
	$ansi_hide_cursor
	$ansi_show_cursor
	$ansi_save_cursor
	$ansi_restore_cursor
	hide_cursor
	show_cursor
	mark_cursor_hidden
	mark_cursor_visible
/;

# ANSI control sequences
our $ansi_reset_line = "\r\e[2K";
our $ansi_clear_to_eol = "\e[0K";
our $ansi_cursor_up = "\e[A";
our $ansi_cursor_down = "\e[B";
our $ansi_hide_cursor = "\e[?25l";
our $ansi_show_cursor = "\e[?25h";

# Tracks whether we have hidden the cursor via hide_cursor() (or marked it
# hidden because something else emitted $ansi_hide_cursor inline through
# info()).  show_cursor() is a no-op unless the cursor is known to be
# hidden, so that "just in case" restoration calls in bail()/bug() don't
# emit unpaired DECTCEM sequences that interleave with prove's progress
# rewriting during tests.
our $__cursor_hidden = 0;
sub hide_cursor {
	return if $__cursor_hidden;
	$__cursor_hidden = 1;
	print STDERR $ansi_hide_cursor;
}
sub show_cursor {
	return unless $__cursor_hidden;
	$__cursor_hidden = 0;
	print STDERR $ansi_show_cursor;
}
sub mark_cursor_hidden  { $__cursor_hidden = 1 }
sub mark_cursor_visible { $__cursor_hidden = 0 }
our $ansi_save_cursor = "\e[s";
our $ansi_restore_cursor = "\e[u";

sub has_tput {
	return 0 unless $ENV{TERM};
	my $out = `/bin/bash -c "type -p tput"`;
	my $rc = $? >> 8;
	return ($rc == 0) ? 1 : 0;
}

sub terminal_width () {
	return $ENV{GENESIS_OUTPUT_COLUMNS} if $ENV{GENESIS_OUTPUT_COLUMNS};
	# Read directly from the controlling terminal so we get the real
	# width even when stdout is a pipe (prove, less, `|` chains).
	# `tput cols` looks at stdout, so it returns the 80-column default
	# in those contexts; stty against /dev/tty sees the actual tty.
	my $sz = _stty_size();
	return $sz->[1] if $sz;
	return 80 unless has_tput();
	return (grep {/^[0-9]*$/} split("\n",`tput cols`))[0] || 80;
}
sub terminal_height () {
	return $ENV{GENESIS_OUTPUT_LINES} if $ENV{GENESIS_OUTPUT_LINES};
	my $sz = _stty_size();
	return $sz->[0] if $sz;
	return 24 unless has_tput();
	return (grep {/^[0-9]*$/} split("\n",`tput lines`))[0] || 24;
}

# _stty_size - [$rows, $cols] via `stty size </dev/tty`, or undef if
# the controlling terminal isn't readable (headless, cron, redirected
# both ways).  Cached per-process; the terminal geometry doesn't
# change often enough to justify a re-probe on every call.
my $__stty_size;
my $__stty_probed;
sub _stty_size {
	return $__stty_size if $__stty_probed;
	$__stty_probed = 1;
	# Pseudo-ttys in CI can lie; require a TERM signal.
	return $__stty_size = undef unless $ENV{TERM};
	my $out = `stty size 2>/dev/null </dev/tty`;
	if (defined $out && $out =~ /^(\d+)\s+(\d+)/) {
		return $__stty_size = [$1, $2];
	}
	return $__stty_size = undef;
}

# Memoised: the probe costs raw-mode I/O on /dev/tty, and the palette
# doesn't change mid-run.  _probed is separate so a failed probe (undef)
# isn't retried on every call.
my $__terminal_colors;
my $__terminal_colors_probed;
sub terminal_colors {
	return $__terminal_colors if $__terminal_colors_probed;
	$__terminal_colors_probed = 1;
	$__terminal_colors = _probe_terminal_colors();
	return $__terminal_colors;
}

sub _probe_terminal_colors {
	open(my $tty, '+<', '/dev/tty') or return undef;

	# Snapshot stty state so we can restore even on die().
	my $orig_stty = `stty -g 2>/dev/null </dev/tty`;
	chomp $orig_stty if defined $orig_stty;
	unless (defined $orig_stty && length $orig_stty) {
		close $tty;
		return undef;
	}

	# Raw mode: no echo, no canonical line-buffering.  Without this
	# the OSC reply would either wait for a newline or echo to the
	# user's screen.
	unless (system('stty raw -echo 2>/dev/null </dev/tty') == 0) {
		close $tty;
		return undef;
	}

	my $query = sub {
		my ($ps) = @_;   # 10 => fg, 11 => bg
		my $seq = "\e]${ps};?\e\\";
		# tmux/screen intercept OSC by default; wrap in passthrough
		# so the outer terminal sees the query and its reply is
		# routed back through the multiplexer.
		if ($ENV{TMUX}) {
			(my $wrapped = $seq) =~ s/\e/\e\e/g;
			$seq = "\ePtmux;$wrapped\e\\";
		}
		syswrite($tty, $seq);
		my $resp = '';
		eval {
			local $SIG{ALRM} = sub { die "timeout\n" };
			alarm 1;
			while (length($resp) < 64) {
				my $c;
				my $n = sysread($tty, $c, 1);
				last unless defined $n && $n > 0;
				$resp .= $c;
				# ST (ESC backslash) or BEL both close an OSC.
				last if $resp =~ /(?:\e\\|\a)\z/;
			}
			alarm 0;
		};
		return $resp;
	};

	my $fg_resp = $query->(10);
	my $bg_resp = $query->(11);

	system("stty '$orig_stty' 2>/dev/null </dev/tty");
	close $tty;

	my $bg = _build_color_entry($bg_resp, 48);
	my $fg = _build_color_entry($fg_resp, 38);
	return undef unless $bg;   # bg drives the light/dark decision

	my $luma = 0.299 * $bg->{rgb}[0] + 0.587 * $bg->{rgb}[1] + 0.114 * $bg->{rgb}[2];
	return {
		fg      => $fg,
		bg      => $bg,
		luma    => $luma,
		is_dark => ($luma < 0.5) ? 1 : 0,
	};
}

# _build_color_entry - turn an OSC 10/11 reply into a per-color hashref {{{
sub _build_color_entry {
	my ($resp, $sgr) = @_;
	my $rgb = _parse_osc_rgb($resp);
	return undef unless $rgb;
	my @rgb256 = map { int($_ * 255 + 0.5) } @$rgb;
	my $hex    = sprintf('%02x%02x%02x', @rgb256);
	my $ansi   = sprintf("\e[%d;2;%d;%d;%dm", $sgr, @rgb256);

	my $ansi16 = _nearest_ansi16(@rgb256);
	my $bright = ($ansi16 >= 8) ? 1 : 0;
	my $base   = $ansi16 % 8;
	# fg uses 30..37 dim / 90..97 bright; bg uses 40..47 / 100..107.
	# The aixterm 90/100 ranges are widely supported and
	# unambiguous compared to the older "1;3Xm" bold-as-bright
	# hack (which some terminals render as bold rather than
	# bright colour).
	my $simple_sgr = ($sgr == 38)
		? sprintf("\e[%dm", ($bright ? 90 : 30) + $base)
		: sprintf("\e[%dm", ($bright ? 100 : 40) + $base);

	return {
		rgb    => $rgb,
		rgb256 => [@rgb256],
		hex    => $hex,
		ansi   => $ansi,
		simple => {
			index  => $base,
			bright => $bright,
			ansi   => $simple_sgr,
		},
	};
}

# }}}
# _nearest_ansi16 - map an RGB triple to the nearest entry of the VGA/xterm 16-colour palette {{{
my @_ansi16_palette = (
	[0,0,0],       # 0  black
	[170,0,0],     # 1  dark red
	[0,170,0],     # 2  dark green
	[170,85,0],    # 3  dark yellow (olive/brown)
	[0,0,170],     # 4  dark blue
	[170,0,170],   # 5  dark magenta
	[0,170,170],   # 6  dark cyan
	[170,170,170], # 7  light grey
	[85,85,85],    # 8  dark grey (bright black)
	[255,85,85],   # 9  bright red
	[85,255,85],   # 10 bright green
	[255,255,85],  # 11 bright yellow
	[85,85,255],   # 12 bright blue
	[255,85,255],  # 13 bright magenta
	[85,255,255],  # 14 bright cyan
	[255,255,255], # 15 white
);
sub _nearest_ansi16 {
	my ($r, $g, $b) = @_;
	my $best_idx = 0;
	my $best_d   = ~0;
	for my $i (0 .. $#_ansi16_palette) {
		my $p = $_ansi16_palette[$i];
		my $d = ($r - $p->[0]) ** 2
		      + ($g - $p->[1]) ** 2
		      + ($b - $p->[2]) ** 2;
		if ($d < $best_d) { $best_d = $d; $best_idx = $i }
	}
	return $best_idx;
}

# }}}
# _parse_osc_rgb - extract [R,G,B] as 0..1 floats from an OSC 10/11 reply {{{
sub _parse_osc_rgb {
	my ($resp) = @_;
	return undef unless defined $resp
		&& $resp =~ /rgb:([0-9a-f]+)\/([0-9a-f]+)\/([0-9a-f]+)/i;
	my @hex = ($1, $2, $3);
	return [ map { my $n = length $_; hex($_) / (16 ** $n - 1) } @hex ];
}

# }}}

my $__is_highcolour = $ENV{TERM} && $ENV{TERM} =~ /256color/;
sub _color {
	my ($fg,$bg) = @_;
	my @c = (  # NOTE: backgrounds only use the darker version unless highcolour terminal
		'Kk',    # dark grey/black)
		'Rr',    # light red/red
		'Gg',    # light green/green
		'Yy',    # yellow/amber
		'Bb',    # light blue/blue
		'MmPp',  # light magenta/magenta/light purple/purple
		'Cc',    # light cyan/dark cyan
		'Ww'     # light grey/white
	);
	my $fid = (grep {$c[$_] =~ qr/$fg/} 0..7 || ())[0] if $fg;
	my $bid = (grep {$c[$_] =~ qr/$bg/} 0..7 || ())[0] if $bg;
	return "" unless defined $fid || defined $bid;
	my @cc;
	if ($__is_highcolour) {
		push(@cc, 38, 5, $fid + ($fg eq uc($fg) ? 8 : 0)) if defined $fid;
		push(@cc, 48, 5, $bid + ($bg eq uc($bg) ? 8 : 0)) if defined $bid;
	} else {
		# Uppercase fg signals the "bright" variant; in low-colour
		# terminals we approximate that by emitting the bold SGR.
		# Guarded on defined $fid so an unset $fg doesn't warn.
		push @cc, "1" if defined($fid) && $fg eq uc($fg);
		push @cc, "3$fid" if defined $fid;
		push @cc, "4$bid" if defined $bid;
	}
	return "\e[".join(";",@cc)."m";
}

sub _colorize {
	my ($c, $msg) = @_;
	return "" unless length($msg);
	return $msg if envset('NOCOLOR');

	my @fmt = ();
	push @fmt, 3 if $c =~ /i/i && !$ENV{TMUX}; # TMUX doesn't support italics
	push @fmt, 4 if $c =~ /u/i;
	my ($fg, $bg) = grep {$_ !~ /^[ui]$/i} split(//, $c);

  my $prefix = (@fmt) ? "\e[".join(";", @fmt)."m" : "";
	if (($fg && $fg eq "*") || ($bg && $bg eq "*")) {
		my @rainbow = ('R','G','Y','B','M','C');
		my $i = 0;
		my $msgc = "";
		foreach my $char (split //, $msg) {
			my $fr = $fg && $fg eq "*" ? $rainbow[$i%6] : $fg;
			my $br = $bg && $bg eq "*" ? $rainbow[($i+3)%6] : $bg;
			$msgc = $msgc . _color($fr,$br)."$char";
			if ($char =~ m/\S/) {
				$i++;
			}
		}
		return "$prefix$msgc\e[0m";
	} else {
		return $prefix._color($fg,$bg)."$msg\e[0m";
	}
}
sub _glyphize {
	my ($c,$glyph) = @_;
	my %glyphs = (
		'-'   => "✘ ", # \x{2718}
		'+'   => "✔ ", # \x{2714}
		'*'   => "\x{2022}",
		' '   => '  ',
		'>'   => "⮀",
		'!'   => "\x{26A0} ",
		'x'   => "\x{2620} ",
		'^-'  => "\x{2B11} ",
		'O'   => "\x{25C7}",
		'@'   => "\x{25C6}",
		'[ ]' => "\x{25FB}",
		'[x]' => "\x{25FC}",
		'X'   => "\x{25FC}",
		'_'   => "\x{00A0}",
	);

	$glyph = $glyphs{$glyph} if !envset('GENESIS_NO_UTF8') && defined($glyphs{$glyph});
	return $glyph unless $c;
	return _colorize($c, $glyph);
}

sub _emojify {
	my $emoji = shift;
	my %emojis = (
		'crystal-ball' => "\x{1F52E}",
		'stop-sign' => "\x{1F6D1}",
		'collision' => "\x{1F4A5}",
		'information' => "\x{2139}\x{FE0F} ",
		'fire' => "\x{1F525}",
		'magnifying-glass' => "\x{1F50E}",
		'detective' => "\x{1F575}\x{FE0F} ",
		'warning' => "\x{26A0}\x{FE0F} ",
		'pancakes' => "\x{1F95E}",
		'tap' => "\x{1F6B0}",
		'memo' => "\x{1F4DD}",
		'notes' => "\x{1F5D2}\x{FE0F} ",
		'printer' => "\x{1F5A8}\x{FE0F} ",
		'tada' => "\x{1F389}",
		'tmyn' => "\x{1F320}",
		'notice' => "\x{1FAA7} ",
		'megaphone' => "\x{1F4E3}",
		'noentry' => "\x{26D4}\x{FE0F}",
	);
	return '' if envset('GENESIS_NO_UTF8');
	return $emojis{$emoji} // '';
}

sub boxify {
	my ($line,$position) = @_;
	return '' unless $line =~ /^(top|line|mid|bot)$/ && $position =~ /^(left|right|span|div)$/;

	my %box_glyphs;
	if (envset('GENESIS_NO_UTF8') || envset('GENESIS_NO_BOXES')) {
		%box_glyphs = (
			top  => ["+", "+", "-", "+"],
			line => ["|", "|", " ", "|"],
			mid  => ["+", "+", "-", "+"],
			bot  => ["+", "+", "-", "+"],
		);
	} else {
		%box_glyphs = (
			top  => ["\x{250F}", "\x{2513}", "\x{2501}", "\x{2533}"], # ┏ ┓ ━ ┳
			line => ["\x{2503}", "\x{2503}", " ",        "\x{2503}"], # ┃ ┃   ┃
			mid  => ["\x{2523}", "\x{252B}", "\x{2501}", "\x{254B}"], # ┣ ┫ ━ ╋
			bot  => ["\x{2517}", "\x{251B}", "\x{2501}", "\x{253B}"], # ┗ ┛ ━ ┻
		);
	}
	return $box_glyphs{$line}[{left=>0,right=>1,span=>2,div=>3}->{$position}];
}

# boxed - a titled box of wrapped paragraphs, as wide as the terminal {{{
sub boxed {
	my ($title, $paragraphs, %opts) = @_;
	my $width = $opts{width} // terminal_width();
	my $inner = $width - 4;

	# A colour tints the frame and puts the title on it; the body keeps its own.
	my $tint  = $opts{colour};
	my $frame = sub { defined $tint ? csprintf("#${tint}{%s}", $_[0]) : $_[0] };

	my $label = csprintf(defined $tint ? "#k${tint}{%s}" : '#Wk{%s}', $title);
	my $fill  = $width - 6 - csize($label);
	my @out   = ($frame->(boxify('top','left') . boxify('top','span') x 2) . " $label " .
		$frame->(boxify('top','span') x ($fill > 0 ? $fill : 0) . boxify('top','right')));

	for my $paragraph (@$paragraphs) {
		my @lines = length($paragraph) ? split(/\n/, wrap($paragraph, $inner)) : ('');
		for my $line (map {csprintf('%s', $_)} @lines) {
			my $pad = $inner - csize($line);
			push @out, $frame->(boxify('line','left')) . " $line" . ' ' x ($pad > 0 ? $pad : 0) .
				' ' . $frame->(boxify('line','right'));
		}
	}
	push @out, $frame->(boxify('bot','left') . boxify('bot','span') x ($width - 2) . boxify('bot','right'));
	return join("\n", @out);
}

# }}}

my $in_csprint_debug=0;
sub csprintf {
	my ($fmt, @args) = @_;
	return '' unless $fmt;
	my $s;
	eval {
		our @trap_warnings = qw/uninitialized/;
		push @trap_warnings, qw/missing redundant/ if $^V ge v5.21.0;
		use warnings FATAL => @trap_warnings;
		$s = sprintf($fmt, @args);
	};
	if ($@) {
		require Carp;
		$Carp::Verbose=1;
		if ($@ =~ /^(Missing|Redundant) argument|Use of uninitialized value/) {
			# A caller's arguments may be secrets, shown only when traced on purpose.
			# Taken first, since the reads below run evals of their own.
			my $err = $@;
			require Genesis;
			Carp::confess($err) if Genesis::secrets_traced();
			die $err._frames_without_args();
		}
		Carp::cluck(@_) if ($ENV{GENESIS_DEV_MODE} || $ENV{GENESIS_TESTING});

		$s = sprintf($fmt, @args); # run again because the error didn't set it
		if (!$in_csprint_debug) {
			$in_csprint_debug = 1;
			require Genesis::Log;
			$Genesis::Log::Logger->debug("Got warning in csprintf: $@");
			$Genesis::Log::Logger->dump_var(template => $fmt, arguments => \@args);
			$Genesis::Log::Logger->dump_stack();
			$in_csprint_debug = 0;
		}
	}
	$s =~ s/#([-IUKRGYBMPCW*]{0,4})@\{([^{}]*(?:{[^}]+}[^{}]*)*)\}/_glyphize($1, $2)/egism;
	$s =~ s/#([-IUKRGYBMPCW*]{1,4})\{([^{}]*(?:{[^}]+}[^{}]*)*)\}/_colorize($1, $2)/egism;
	$s =~ s/#E\{([^\}]*)\}/_emojify($1)/egism;
	return $s;
}

# _frames_without_args - the calling frames, as confess lists them, less their arguments
sub _frames_without_args {
	my ($i, @frames) = (1);
	while (my @c = caller($i++)) {
		push @frames, "\t$c[3] called at $c[1] line $c[2]\n";
	}
	return join('', @frames);
}

sub plain_error {
	my ($err) = @_;
	# An error bail raised goes on whole: the next bail reads its message as
	# it was written, and keeps its state and its exit code.  It is asked by
	# what it can do and not by its class, which this module does not load.
	return wantarray ? ($err, 1) : $err
		if Scalar::Util::blessed($err) && $err->can('msg') && $err->can('rendered');
	$err //= '';
	$err =~ s/\e\[[0-9;]*m//g;
	$err =~ s/^\s+|\s+$//g;
	my $prefix = qr/\[FATAL\][ \t]*/;
	my $raised = ($err =~ s/^$prefix//) ? 1 : 0;
	if ($raised) {
		# Lines the earlier bail wrapped to the terminal join back into
		# paragraphs, and the indent it gave them goes, so the next message
		# wraps the text once and indents every paragraph the same
		$err = join("\n\n", map {
			my $paragraph = s/^\s+|\s+$//gr =~ s/^$prefix//r;
			$paragraph =~ s/\s*\n\s*/ /gr
		} split(/\n[ \t]*\n/, $err));
	}
	return wantarray ? ($err, $raised) : $err;
}

sub decolorize {
	my ($s) = @_;
	$s =~ s/#([-IUKRGYBMPCW*]{1,4})\@\{([^{}]*(?:{[^}]+}[^{}]*)*)\}/"#${1}{"._glyphize('',$2)."}"/egism;
	$s =~ s/#([-IUKRGYBMPCW*]{1,4})\{([^{}]*(?:{[^}]+}[^{}]*)*)\}/$2/gism;
	$s =~ s/#E\{[^\}]+}//g; # remove any emojis
	$s =~ s/\e[[0-9;]*m//g; # remove any already converted to ansi colors
	return $s
}

sub csize {
	my $str = shift;
	return _columns(decolorize($str) . join('', map {csprintf($_)} $str =~ m/#E\{[^\}]+}/g));
}

# _columns - the terminal columns a string with no markup takes {{{
sub _columns {
	my ($text) = @_;
	my $none = () = $text =~ /[\p{Mn}\p{Me}\x{200B}-\x{200D}\x{FE00}-\x{FE0F}]/g;
	my $wide = () = $text =~ /[\p{Ea=W}\p{Ea=F}]/g;
	return length($text) - $none + $wide;
}

# }}}
# _open_groups - the colour groups still open once a piece of text is read {{{
sub _open_groups {
	my ($text, @open) = @_;
	# A brace that opens no colour group, a glyph's or the text's own, is
	# kept as '' so that the brace closing it is not taken for a group's.
	while ($text =~ /(#[-IUKRGYBMPCW*]{1,4}\{)|(\{)|\}/gi) {
		if    (defined $1) {push @open, $1}
		elsif (defined $2) {push @open, ''}
		else               {pop @open}
	}
	return @open;
}

# }}}
# _group_break - what closes the open colour groups, and what opens them again {{{
sub _group_break {
	my @open = @_;
	return ('', '') if !@open || grep {$_ eq ''} @open;
	return ('}' x @open, join('', @open));
}

# }}}

sub wrap {
	my ($str, $width, $prefix, $indent, $continue_prefix, $init_col) = @_;
	$prefix ||= '';
	$indent ||= csize($prefix);
	$continue_prefix ||= '';
	my $continue_length =csize($continue_prefix);

	my $results = "";
	my $prefix_length;
	$prefix_length = csize($prefix);
	my $sep = $prefix;
	$sep .= ' ' x ($indent - $prefix_length) if $indent > $prefix_length;
	$sep = ' ' x ($init_col) if $init_col;
	my ($sub_indent, $sub_prefix);
	my @blocks = split(/\r?\n/, $str, -1);
	push @blocks, '' unless @blocks; # '' doesn't split

	# The colour groups open where the line so far ends.  A line never ends
	# inside one: it is closed there and opened again on the next, since
	# markup inside a group, a continuation prefix's say, is not rendered.
	my @open;
	my $reopened = '';
	for my $block (@blocks) {
		if ($width < 0) {
			# Raw mode, just indent on newlines...
			$results .= $sep . $block . "\n";
			$sep = ' ' x $indent;
			next
		}

		$block =~ s/^\[\[(.*?)>>\[\[(.*?)>>/\[\[$1$2>>/
			while $block =~ m/^\[\[(.*?)>>\[\[(.*?)>>/;
		if ($block =~ /^\[\[(.*?)>>(.*)$/) {
			$sep = $sep . $1;
			$sub_indent = csize($1);
			$block = $2;
		} else {
			$sub_indent = 0;
		}
		my @block_bits = split(/(\s+)/, $block, -1);
		push(@block_bits, '','') unless @block_bits;
		my ($word, $next_sep);
		my $line = "";
		while (@block_bits) {
			($word, $next_sep, @block_bits) = @block_bits;
			my @after = _open_groups($word, @open);
			if (csize($line . $sep . $word . (_group_break(@after))[0]) > $width && $line) {
				my ($close, $again) = _group_break(@open);
				$results .= $line . $close . "\n";
				$line = $continue_prefix . ' ' x ($indent + $sub_indent - $continue_length) . $again;
				$sep = '';
			}
			$line .= $sep . $word;
			@open = @after;
			$sep = $next_sep;
		}
		my ($close, $again) = _group_break(@open);
		if ($line eq (' ' x $indent) . $reopened) {
			# Nothing on the line: it stays blank, and what was open stays open.
			$results .= "\n";
		} else {
			$results .= "$line$close\n";
			$reopened = $again;
		}
		$sep = ' ' x $indent . $reopened;
	}
	chop $results;
	$results = substr($results,$init_col) if $init_col;
	return $results;
}

sub fix_wrap {
	my @msg = @_;
	my $fmt = "%s";
	$fmt = shift(@msg) if @msg > 1;

	my $msg = sprintf($fmt,@msg);
	$msg =~ s/^(\n*)(.*?)\n*\z/$2/s;
	my $blanks = $1 || "\n";

	my ($c, $prefix,$sub_msg);
	if (($c,$prefix,$sub_msg) = $msg =~ m/^#([^\{]*)\{(\[[A-Z]*\])} (.*)/s) {
		my $indent = ' ' x (length($prefix)+1);
		$msg = $sub_msg;
		$msg =~ s/\n$indent([^ ])/ $1/sg;
		$msg =~ s/\n /\n\n/g;
	}

	return $msg;
}

sub colored_block {
  my ($text, $fg, $bg) = @_;
	return $text if envset('NOCOLOR');
  my $bg_ansi = _color($fg,$bg);  # Use existing color helper
  my $erase_eol = "\e[K";
  my $reset = "\e[0m";

  return join("\n",
    map { "${bg_ansi}${_}${erase_eol}${reset}" }
    split(/\n/, $text, -1)
  );
}

sub bullet { # [type,] msg, [{option: value, ...}]
	my $msg = shift;
	(my $type, $msg) = ($msg, shift) if (scalar(@_) % 2 > 0);
	my (%opts) = @_;

	$type ||= '';
	$opts{symbol} ||= $type eq 'good'  ? '#@{+}' :
	                  $type eq 'bad'   ? '#@{-}' :
	                  $type eq 'warn'  ? '#@{!}' :
	                  $type eq 'empty' ? '#@{ }' :
                                       '#@{*}' ;

	$opts{color}  ||= $type eq 'good'  ? 'G' :
	                  $type eq 'bad'   ? 'R' :
	                  $type eq 'warn'  ? 'Y' :
	                                     '-'  ;

	$opts{indent} = 2 unless exists($opts{indent});
	my ($lbox,$rbox) = !$opts{box} ? ('','') :
		(ref($opts{box}) eq 'ARRAY' ? @{$opts{box}} : ('[',']'));

	if ($opts{symbol} =~ m/^#\@\{([^\}]+)\}$/) {
		$opts{symbol} = '#'.$opts{color}.'@{'.$1.'}';
	} else {
		$opts{symbol} = '#'.$opts{color}.'{'.$opts{symbol}.'}';
	}

	my $out=sprintf('%*.*s%s%s%s %s',
	                 $opts{indent},$opts{indent},'',
	                       $lbox,
	                           $opts{symbol},
	                              $rbox,
	                                 $msg);
	return $out;
	1;
}
# checkbox - make a checkbox (convencience bullet subset) {{{
sub checkbox {
	return bullet($_[0] eq 'warn' ? 'warn' : ($_[0] && $_[0] ne 'error' ? 'good' : 'bad'), '', box => 1, inline => 1, indent => 0);
}
# }}}

sub in_controlling_terminal {
	-t STDIN && -t STDOUT;
}

sub get_io_target {
	my ($target) = shift//\*STDOUT;
	return 'terminal' if -t $target;
	return 'pipe' if -p $target;
	if (-f $target) {
		# Try to determine the actual file path
		require File::stat;
		my $stat = File::stat::stat($target);
		my $dev = $stat->dev;
		my $ino = $stat->ino;
		opendir my $dh, '/proc/self/fd' or return 'file';
		while (my $file = readdir $dh) {
			next if $file =~ /^\.\.?$/; # skip . and ..
			my $link = readlink("/proc/self/fd/$file");
			next unless defined $link;
			my $link_stat = File::stat::stat($link);
			# stat can return undef when the symlink target is gone
			# (e.g. an unlinked tempfile that the handle still holds open).
			next unless $link_stat
				&& $link_stat->dev == $dev && $link_stat->ino == $ino;
			closedir($dh);
			return $link;
		}
		closedir($dh);
		return 'file';
	}
	return 'unknown device';
}

sub build_markdown_table {
	# Convert a markdown table to a table with automatic column widths
	# and alignment.

	# First, we need to parse the markdown table into a data structure
	# that we can work with.  We'll use a regex to do this.
	my ($table, %opts) = @_;
	my $rows = [
		map {s/^\s*\|\s*//r =~ s/\s*\|\s*$//r}
		split(/\n/, $table)
	];
	my @headers = ();
	my @col_align = ();
	my $blank_rows = 0;
	while (@$rows && $rows->[0] =~ m/^\s*$/) {
		shift @$rows;
		$blank_rows++;
	}
	if ($rows->[1] =~ m/^:?---+/) {
		@headers = split(/ *\| */, shift @$rows, -1);
		@col_align = map {m/^:-/ ? (m/-+:$/ ? 'c' : 'l' ) : (m/-:$/ ? 'r' : 'l')} split(/\s*\|\s*/, shift @$rows, -1);
	}
	my @data = map {[split(/ *\| */,$_,-1)]} @$rows;
	my @col_min_widths = map {length($_)+2} @headers;
	my @col_max_widths = @col_min_widths;
	for my $row (@data) {
		for my $i (0..$#$row) {
			# Determine the minimum width of each column by the length of the longest word
			# in each column.
			my $longest_word = (sort {length($b) <=> length($a)} split(/\s+/, $row->[$i]//''))[0] // 0;
			$col_min_widths[$i] = length($longest_word) if length($longest_word) < ($col_min_widths[$i]//0);

			# Determine the total width of each column by the length of the longest line
			$col_max_widths[$i] = length($row->[$i]) if length($row->[$i]) > ($col_max_widths[$i]//0);
		}
	}

	# Next, we'll determine the maximum width of each column as a percentage of the
	# total width of the table.
	my $total_width = ($opts{width}//terminal_width());
	my $total_content_width = $total_width - scalar(@headers) * 3 - 1;
	my $min_row_width = 0;
	my $max_row_width = 0;
	$min_row_width += $_ for @col_min_widths;
	$max_row_width += $_ for @col_max_widths;
	my @col_widths = ();
	if ($min_row_width > $total_content_width) {
		$total_content_width = $min_row_width;
		@col_widths = @col_min_widths;
	} elsif ($max_row_width > $total_content_width) {
		my $extra_width = $total_content_width - $min_row_width;
		@col_widths = map {
			int($col_min_widths[$_] + $extra_width * ($col_max_widths[$_] - $col_min_widths[$_]) / ($max_row_width - $min_row_width))
		} 0..$#col_min_widths;
		my $total_col_widths = 0;
		$total_col_widths += $_ for @col_widths;
		my $diff = $total_content_width - $total_col_widths;
		my $index_of_longest_col = (sort {$col_widths[$b] <=> $col_widths[$a]} 0..$#col_widths)[0];
		$col_widths[$index_of_longest_col] += $diff;

	} elsif ($opts{expand}) {
		my $extra_width = $total_content_width - $max_row_width;
		if ($max_row_width == $min_row_width) {
			@col_widths = map {int($col_max_widths[$_] / $max_row_width * $total_content_width)} 0..$#col_max_widths;
		} else {
			@col_widths = map {
				$col_max_widths[$_] + int($extra_width * ($col_max_widths[$_] - $col_min_widths[$_]) / ($max_row_width - $min_row_width)||1)
			} 0..$#col_max_widths;
		}
		my $total_col_widths = 0;
		$total_col_widths += $_ for @col_widths;
		my $diff = $total_content_width - $total_col_widths;
		my $index_of_shortest_col = (sort {$col_widths[$a] <=> $col_widths[$b]} 0..$#col_widths)[0];
		$col_widths[$index_of_shortest_col] += $diff;
	} else {
		@col_widths = @col_max_widths;
	}

	# Finally, we'll render each row of the table with the appropriate column widths
	# and alignment.
	return "\n" x $blank_rows .
		# Top line
		boxify(top => 'left') .
		join(boxify(top => 'div'), map {
			boxify(top => 'span') x (2 + $col_widths[$_])
		} 0..$#headers) .
		boxify(top => 'right')."\n" .
		# Header line
		boxify(line => 'left') .
		join(boxify(line => 'div'), map {
			csprintf("[1;7m ")._align($headers[$_], $col_widths[$_], $col_align[$_]).csprintf(" [0m")
		} 0..$#headers) .
		boxify(line => 'right')."\n" .
		# Content lines
		join("", map {
			boxify(mid => 'left') .
			join(boxify(mid => 'div'), map {
				boxify(mid => 'span') x (2+ $col_widths[$_])
			} 0..$#headers) .
			boxify(mid => 'right')."\n" .
			_multiline_row($_, \@col_widths, \@col_align)
		} @data) .
		# Bottom line
		boxify(bot => 'left') .
		join(boxify(bot => 'div'), map {
			boxify(bot => 'span') x (2+ $col_widths[$_])
		} 0..$#headers) .
		boxify(bot => 'right')."\n";
}

# tableify - rule-only, edge-free variant of build_markdown_table
sub tableify {
	my ($table, %opts) = @_;

	my $rows = [
		map { s/^\s*\|\s*//r =~ s/\s*\|\s*$//r }
		split(/\n/, $table)
	];
	my $blank = 0;
	while (@$rows && $rows->[0] =~ m/^\s*$/) { shift @$rows; $blank++ }
	return '' unless @$rows >= 1;

	my @headers = split(/\s*\|\s*/, shift @$rows, -1);
	my @align;
	if (@$rows && $rows->[0] =~ m/^\s*:?-+/) {
		@align = map { m/^:-/ ? (m/-+:$/ ? 'c' : 'l') : (m/-:$/ ? 'r' : 'l') }
		             split(/\s*\|\s*/, shift @$rows, -1);
	}
	@align = ('l') x @headers unless @align;
	my @data = map { [split(/\s*\|\s*/, $_, -1)] } @$rows;

	my @w = map { csize($_) } @headers;
	for my $row (@data) {
		for my $i (0..$#$row) {
			my $c = csize($row->[$i] // '');
			$w[$i] = $c if $c > $w[$i];
		}
	}

	# Each cell occupies " <content padded to col width> ", so the
	# horizontal-rule width is sum(widths) + 2 per column.
	my $rule_width = 0;
	$rule_width += 2 + $_ for @w;

	my ($heavy, $light) = (envset('GENESIS_NO_UTF8') || envset('GENESIS_NO_BOXES'))
		? ('=', '-')
		: ("\x{2501}", "\x{2500}");

	# Wrap $text in a csprintf colour marker iff $marker is a
	# non-empty string.  Passing undef or '' is a no-op.
	my $tint = sub {
		my ($text, $marker) = @_;
		return $text unless defined $marker && length $marker;
		return csprintf("#%s{%s}", $marker, $text);
	};

	my $cells = sub {
		my $cells = shift;
		join '', map {
			" " . _align($cells->[$_] // '', $w[$_], $align[$_]) . " "
		} 0..$#$cells;
	};

	my $header_line = exists $opts{header}
		? $tint->($cells->(\@headers), $opts{header})
		: "\e[1m".$cells->(\@headers)."\e[0m";

	my @data_lines;
	for my $i (0..$#data) {
		my $marker = ($i % 2 && defined $opts{other_row}) ? $opts{other_row} : $opts{row};
		push @data_lines, $tint->($cells->($data[$i]), $marker);
	}

	my $hrule = sub { $tint->(shift() x $rule_width, $opts{line}) };
	my $data_block = @data_lines ? join("\n", @data_lines) . "\n" : "";

	return "\n" x $blank
	     . $hrule->($heavy)  . "\n"
	     . $header_line       . "\n"
	     . $hrule->($light)  . "\n"
	     . $data_block
	     . $hrule->($heavy)  . "\n";
}

my $last_indent = -1;
my $last_block = '';
my $last_num = 0;
sub build_markdown_list {
	# Render a markdown list to the terminal, wrapping it to the terminal width.
	# It will detect if the list is ordered or unordered and render it as such.
	my ($type, $block, %opts) = @_;
	my $width = $opts{width} // terminal_width();
	my @li = ();
	my $indicator = $type eq 'list' ? '[-+\*]' : '\d+\.';
	my @lines = split(/\n/, $block);
	while (@lines) {
		my $line = shift @lines;
		if ($line =~ m/^(\s*)(${indicator})\s+(.*?)\s*$/) {
			my ($item, $point, $indent) = ($3, $2, length($1)+2);
			$last_num = $last_num + 1
				if ($type eq 'numbered_list');
			$point = $type eq 'numbered_list'
				? sprintf('%2d. >>', $last_num)
				: bullet($point, '>>', indent => 0);
			push @li, '[['.(' 'x ($indent - 2)).$point.$item;
			$li[-1] = "\n" . $li[-1] if scalar(@li) > 1; # Separate multiple lists in the same block
			$last_indent = $indent;
		} elsif (!@li) {
			# Handle code blocks in list items
			if ($line =~ m/\A\s*```+\s*$/) {
				while (@lines && $line !~ m/.+^\s*```\z/m) {
					$line .= "\n" . shift @lines;
					last if $line =~ m/^\s*```+\z/m;
				}
				my $codeblock_indent = $line =~ m/\A( \s)/ ? $1 : '';
				# Strip the indent from the code block
				$line =~ s/^${codeblock_indent}//gm;
				push @li, build_markdown_codeblock($line, %opts, indent => length($codeblock_indent), padding => 0);
			} else {
				# Continuation of previous list item from previous block
				push @li, '[['.(' 'x ($last_indent)).'>>'.$line =~ s/^\s+//r;
			}
		} else {
			# Continuation of previous list item in this block
			# TODO: do we need to track the previous indent level?
			$li[-1] .= $line =~ s/^\s+/ /r;
		}
	}
	$last_block = $type;
	return wrap(join("\n", @li), $width);
}

sub build_markdown_codeblock {
	# Render a markdown code block to the terminal, wrapping it to the terminal width.
	my ($block, %opts) = @_;
	my $width = $opts{width} // terminal_width();
	my $indent = $opts{indent} // 0;
	my $padding = $opts{padding} // 4;
	my $code_width = $width - $indent - ($padding * 2);
	my $prefix = ' ' x $indent;
	my $rendered_block = '';
	$block =~ s/^\s*```.*\n//;
	$block =~ s/\n\s*```.*\n?$//;
	my $codecolor = $Genesis::RC->get('ui.colors.code');
	return join("\n", map {
		csprintf("%s%s#%s{%-*.*s}", $prefix, ' ' x $padding, $codecolor, $code_width, $code_width, elipses($_, $code_width))
	} split(/\n/, $block));
}

sub build_markdown_paragraph {
	# Render a markdown paragraph to the terminal, wrapping it to the terminal width.
	# The current code will takes any prefix padding from the first line of the
	# paragraph and apply it to the rest of the lines, regardless of the prefix
	# padding of the rest of the lines.  This simplification may be altered in the
	# future if it becomes a problem.
	my ($block, %opts) = @_;
	my $width = $opts{width} // terminal_width();
	my $prefix = $opts{indent}
		? ' ' x $opts{indent}
		: $opts{prefix}
		? $opts{prefix}
		: $block =~ m/\A(\s+)/ ? $1 : '';
	$block =~ s/\A\s+//;
	my @sub_blocks = split(/\n{2,}/, $block);
	return join("\n$prefix\n", map {wrap(
		$_ =~ s/\s+/ /gr =~ s/\. ([^ ])/.  $1/gr,
		$width - length($prefix),
		$prefix
	)} @sub_blocks);
}

sub build_markdown_blockquote {
	# Render a markdown blockquote to the terminal, wrapping it to the terminal width.
	my ($block, %opts) = @_;
	my $width = $opts{width} // terminal_width();
	my $indent = $opts{indent} // 2;
	my $rendered_block = '';
	$block =~ s/^\s*>\s*//;
	$block =~ s/\n\s*>\s*//g;
	return wrap($block, $width, ' ' x $indent, $indent);
}

sub process_markdown_block {
	# Render a markdown block to the terminal, wrapping it to the terminal width.
	# It will detect if the block is a table and render it as such.
	# It will also render inline formatting such as bold, italic, and code.
	my ($block, %opts) = @_;
	my $width = $opts{width} // terminal_width();

	# Check for embedded links
	my $links = $opts{links};
	$block =~ s/\[([^\]]+)\]\(## "(.*?)"\)/$1 [#i{$2}]/g;
	while ($block =~ s/\[([^\]]+)\](?:\((.*?)\)|(\[\d+\])|\[([^\]]+)\])/"#Bu{$1}".superscript(scalar(@$links)+1)/e) {
		push @$links, [$1, $2||$3||$4];
	}

	while ($block =~ m/(^\s*(\[\d+\]): (.*?)(?:\n|$))/) { # Footnote link references
		my $line = $1;
		my $ref = $2;
		my $link = $3;
		for my $i (0..$#$links) {
			if ($links->[$i][1] eq $ref) {
				$links->[$i][1] = $link;
			}
		}
		$block =~ s/\Q$line\E//;
		return '' unless $block =~ m/\S/;
	}

	# Old-style link references
	if ($block =~ m/(^\[([^\]]+)]: (http.*))$/) {
		my ($line, $ref, $url) = ($1, $2, $3);
		my ($link) = grep {$_->[1] eq $ref} @$links;
		if ($link) {
			$link->[1] = $url;
			$block =~ s/\Q$line\E//;
			return ''
		}
	}


	# Check for inline formatting (except for code blocks)
	unless ($block =~ m/^\s*```/) {
		$block =~ s/\*\*([^ \*][^\*]*)\*\*/[1;36m$1[0m/gs unless envset('GENESIS_NOCOLOR');
		$block =~ s/\*([^ \*][^\*]*)\*/[3m$1[0m/gs unless envset('GENESIS_NOCOLOR');
		$block =~ s/([^`])`([^ `][^`]*)`/$1#kK{$2}/gs unless envset('GENESIS_NOCOLOR');
		$block =~ s/~~(.*?)~~/[9m$1[0m/gs unless envset('GENESIS_NOCOLOR');
	}

	if ($block =~ m/^(\s*)[-+\*] / || ($last_block eq 'list' && $block =~ m/^(\s*)\S/ && $last_indent == length($1))) {
		# Unordered list
		return build_markdown_list('list', $block, %opts);
	} elsif ($block =~ m/^\s[1-9]\d*\.\s/ || ($last_block eq 'numbered_list' && $block =~ m/^(\s*)\S/ && $last_indent == length($1))) {
		# Numbered list
		return build_markdown_list('numbered_list', $block, %opts);
	}

	$last_indent = -1;
	$last_block = '';
	$last_num = 0;
	if ($block =~ m/^\s*```/) {
		# Code block
		return build_markdown_codeblock($block, %opts);
	} elsif ($block =~ s/^\s*(#+)\s//) {
		# Header
		my $block_level = length($1);
		if ($block_level == 1) {
			# TODO: wrap to terminal width instead of truncating
			$block = sprintf("#Ck{%s\n%-*.*s\n%s}", '=' x $width, $width, $width, decolorize($block), '=' x $width);
		} elsif ($block_level == 2) {
			$block = sprintf("#G{%s\n%s}", decolorize($block), '-' x length($block));
		} elsif ($block_level == 3) {
			$block = sprintf("#Yu{%s}", $block);
		} elsif ($block_level == 4) {
			$block = sprintf("#Mi{%s}", $block);
		}
		return wrap($block, $width);
	} elsif ($block =~ m/^\s*>\s*/) {
		# Blockquote
		return build_markdown_blockquote($block, %opts);
	} elsif ($block =~ m/^\|? ?:?---+:? ?\|/m) {
		# Table
		# TODO: support headerless tables
		return build_markdown_table($block, %opts);
	} else {
		# Paragraph
		return build_markdown_paragraph($block, %opts);
	}
}

sub render_markdown {
	my ($md, %opts) = @_;
	$last_indent = -1;
	$last_block = '';
	$last_num = 0;
	my $links = [];
	my @blocks = split(/\n{2,}/, $md =~ s/\r\n/\n/gr);

	# TODO: instead of preemptively joining fractured blocks, it might be better
	#       to pass in all the remaining blocks and let each block processor
	#       decide if it should join with the next block or not.
	#
	#       Design considerations:
	#       - Global replacements for formatting can be done per sub-block, which
	#         is important for things like code blocks embedded in lists.

	# Join any fractured code blocks
	my $i = 0;
	while ($i < @blocks) {
		if ($blocks[$i] =~ m/\A\s*```/m && $blocks[$i] !~ m/^\s*```\z/m) {
			my $j = $i+1;
			while ($j < @blocks) {
				$blocks[$i] .= "\n\n".$blocks[$j];
				splice(@blocks, $j, 1);
				last if $blocks[$i] =~ m/^\s*```\z/m;
			}
		}
		$i++;
	}

	# Ensure blockquote blocks are actually blockquotes
	$i = 0;
	while ($i < @blocks) {
		if ($blocks[$i] =~ m/^\s*```/m) {
			$i++;
			next;
		}
		if ($blocks[$i] =~ m/^\s*>\s/m) {
			my @sub_blocks = ();
			my $in_blockquote = 0;
			my $blockquote_lines = split(/\n/, $blocks[$i]);
			my $sub_block = '';
			for my $line (split(/\n/, $blocks[$i])) {
				if ($line =~ m/^\s*>\s/) {
					push @sub_blocks, $sub_block if $sub_block && !$in_blockquote;
					$in_blockquote = 1;
					$sub_block .= $line."\n";
				} else {
					push @sub_blocks, $sub_block if $sub_block && $in_blockquote;
					$in_blockquote = 0;
					$sub_block = $line."\n";
				}
			}
			push @sub_blocks, $sub_block if $sub_block;
			splice(@blocks, $i, 1, @sub_blocks)
				if (scalar(@sub_blocks));
			$i += scalar(@sub_blocks) - 1;
		}
		$i++;
	}

	# Separate header blocks from the rest of the blocks
	$i = 0;
	while ($i < @blocks) {
		if ($blocks[$i] =~ m/^\s*#+/) {
			my ($header, $rest) = split(/\n/, $blocks[$i], 2);
			splice(@blocks, $i, 1, $header, $rest) if $rest;
		}
		$i++;
	}

	my $output = csprintf("%s\n",
		join("\n\n", map {
			process_markdown_block($_, %opts, links => $links)
		} @blocks)
	);
	if (scalar(@$links)) {
		$output .= process_markdown_block("### Links", %opts);
		$output .= "\n" . join("\n", map {
			"[".($_+1)."] ".$links->[$_][1]
		} 0..$#$links) . "\n";
	}
	return $output;
}

sub _align {
	my ($str, $width, $align) = @_;
	my $len = csize($str);
	return $str if $len >= $width;
	my $pad = $width - $len;
	return $align eq 'l'
	? $str . ' ' x $pad
	: $align eq 'r'
	? ' ' x $pad . $str
	: ' ' x int($pad/2) . $str . ' ' x int($pad/2 + $pad % 2);
}

sub _multiline_row {
	# TODO: alternate row colors
	#       wrap cells to minimize total row height
	my ($row, $col_widths, $col_align) = @_;
	my @cells = map {[
		split(/\n|<br>/,
			wrap($row->[$_], $col_widths->[$_]) # TODO: support for inline formatting
		)
	]} 0..$#$row;
	my $num_lines = (sort {$b <=> $a} map {scalar(@$_)} @cells)[0] || 1;
	my $rendered_row = '';
	for my $i (0..$num_lines-1) {
		$rendered_row .=
			boxify(line => 'left') .
			join(boxify(line => 'div'), map {
				" ".
				_align($cells[$_][$i] // '', $col_widths->[$_], $col_align->[$_]) .
				" "
			} 0..$#cells) .
			boxify(line => 'right')."\n";
	}
	return $rendered_row;
}

sub superscript {
	return "[#i{*".shift."}]" if envset('GENESIS_NO_UTF8');
	my $superscript = {
		'0' => "\x{2070}",
		'1' => "\x{00B9}",
		'2' => "\x{00B2}",
		'3' => "\x{00B3}",
		'4' => "\x{2074}",
		'5' => "\x{2075}",
		'6' => "\x{2076}",
		'7' => "\x{2077}",
		'8' => "\x{2078}",
		'9' => "\x{2079}",
	};
	return join('', map {$superscript->{$_}} split(//, shift));
}

sub elipses {
	my ($str, $len) = @_;
	return $str if length($str) <= $len;
	return substr($str, 0, $len-3) . '...';
}

sub get_control_picture {
	my $byte = shift;
	return csprintf("#Y{%s}", chr(0x2400 + $byte)) if $byte < 32;
	return chr($byte) if ($byte <= 126);
	return csprintf("#y{%s}", chr(0x2421 + $byte)) if ($byte == 127);
	return csprintf("#R{%s}", chr(0x2420 + $byte));
}

sub string_to_hex {
	my ($str) = @_;

	my $offset = 0;
	while ($str) {
		my $block = substr($str, 0, 16, '');     # Take 16 bytes worth
		my $hex = '';
		my $printable = '';
		my @bytes = unpack('C*', $block);
		for my $byte (@bytes) {
			$hex .= sprintf("%02x ", $byte);
			$printable .= get_control_picture($byte);
		}

		# Format in columns
		printf("%04x  %-48s |%s|\n",
			$offset,
			$hex,
			$printable,
		);
		$offset += 16;
	}
}

# TODO: paint($str, $colour) -- recolour only the uncoloured runs of a string
#       that already carries colour codes, so a caller can tint a whole block
#       (alternating table rows, say) without disturbing the styling already
#       in it.  Open: whether it overrides a default-colour dash, and whether
#       italic/underline can be applied the same way.
#
# TODO: markdown rendering handles paragraph rewrapping, but an internal <br>
#       should become a newline without requiring a surrounding blank line.

### STDIN Manipulation Functions {{{

my ($stdin_r, $stdin_w, $stdin_orig);

# set_stdin - redirect STDIN to read from provided input {{{
sub set_stdin {
	my $input = shift;

	if (defined($stdin_orig)) {
		# Already redirected, close existing handles
		close $stdin_r if $stdin_r;
	} else {
		# First time redirection, create original STDIN handle
		open $stdin_orig, '<&', \*STDIN or die "can't dup STDIN: $!";
	}

	# First time redirection
	pipe($stdin_r, $stdin_w) or die "can't create pipe: $!";
	open STDIN, '<&', $stdin_r or die "can't dup pipe to STDIN: $!";
	print $stdin_w $input;
	close $stdin_w;
	return;
}

# }}}
# reset_stdin - restore original STDIN {{{
sub reset_stdin {
	return unless defined($stdin_orig); # Nothing to restore
	open STDIN, '<&', $stdin_orig or die "can't restore STDIN: $!";
	close $stdin_orig;
	$stdin_orig = undef;
	close $stdin_r;
	$stdin_r = undef;
	$stdin_w = undef;
	return;
}

# }}}
# }}}

1;
