use v5.14;
use warnings;
use utf8;
use Encode qw(encode);
use File::Temp qw(tempdir);

use Test::More;

use App::Greple::xlate::deepl;

local $App::Greple::xlate::deepl::lang_from = 'ORIGINAL';
local $App::Greple::xlate::deepl::lang_to = 'TR';
local $App::Greple::xlate::deepl::auth_key;
local $App::Greple::xlate::glossary;
local @App::Greple::xlate::contexts;

is_deeply(
    [ App::Greple::xlate::deepl::deepl_command() ],
    [ 'deepl', 'text', '--to', 'TR' ],
    'plain translation does not enable XML handling',
);

is_deeply(
    [ App::Greple::xlate::deepl::_marker_tags(
        '<person id="1" /> and <company id="2" />') ],
    [ 'company', 'person' ],
    'category tags are detected without mask options',
);
is_deeply(
    [ App::Greple::xlate::deepl::deepl_command('company', 'person') ],
    [ 'deepl', 'text', '--to', 'TR', '--tag-handling', 'xml',
      '--non-splitting-tags', 'company,person' ],
    'all detected category tags are protected by DeepL XML handling',
);

my $raw = "A & B < C; keep <person id=\"3\" /> here\n";
my $xml = App::Greple::xlate::deepl::_xml_wrap($raw);
is($xml,
   qq{<xlate>A &amp; B &lt; C; keep <person id="3"/> here\n</xlate>},
   'masked payload is converted to well-formed XML');
is(App::Greple::xlate::deepl::_xml_unwrap("$xml\n", $raw), $raw,
   'XML wrapper and entities round trip exactly');

my $adjacent = "<m id=\"1\" /> <m id=\"2\" /> module\n";
my $response = qq{<xlate><m id="1"/><m id="2"/> modül\n</xlate>\n};
is(App::Greple::xlate::deepl::_xml_unwrap($response, $adjacent),
   "<m id=\"1\" /> <m id=\"2\" /> modül\n",
   'separator between consecutive placeholders is restored');

subtest 'clipboard encoding' => sub {
    local $INC{'Clipboard.pm'} = $INC{'Clipboard.pm'} || 1;
    my ($copied, $to_return);
    no warnings qw(once redefine);
    local *Clipboard::import = sub {};
    local *Clipboard::copy   = sub { $copied = $_[1] };
    local *Clipboard::paste  = sub { $to_return };

    my $run_clipboard = sub {
        my ($input) = @_;
        local $App::Greple::xlate::deepl::tty = \"\n";
        my $stderr = '';
        local *STDERR;
        open STDERR, '>', \$stderr or die "open STDERR: $!";
        return App::Greple::xlate::deepl::clipboard($input);
    };

    # (a) $_ has UTF-8 flag (e.g. Japanese source), paste returns raw UTF-8 bytes (Xclip)
    {
        local $_ = "日本語の原文\n";
        ok(utf8::is_utf8($_), 'precondition: $_ has UTF-8 flag');
        $to_return = encode('utf8', "翻訳結果\n");
        ok(!utf8::is_utf8($to_return), 'precondition: pasted data is raw UTF-8 bytes');

        my $got = eval { $run_clipboard->("日本語の原文\n") };
        is($@, '', 'no exception when $_ has UTF-8 flag and paste returns UTF-8 bytes');
        is($got, "翻訳結果\n", 'raw UTF-8 bytes from paste are decoded regardless of $_');
        ok(utf8::is_utf8($got), 'decoded clipboard result has UTF-8 flag');
    }

    # (b) $_ lacks UTF-8 flag (ASCII source), paste returns decoded string (MacPasteboard)
    {
        local $_ = "English source\n";
        ok(!utf8::is_utf8($_), 'precondition: $_ lacks UTF-8 flag');
        $to_return = "日本語の翻訳\n";
        ok(utf8::is_utf8($to_return), 'precondition: pasted data is already decoded');

        my $got = eval { $run_clipboard->("English source\n") };
        is($@, '', 'no wide-character decode error when paste is already decoded');
        is($got, "日本語の翻訳\n", 'already-decoded clipboard text is returned intact');
    }

    # (c) Japanese internal string passed to Clipboard->copy and Xclip-style round-trip
    {
        local $_ = "日本語のテキスト\n";
        my $from = "日本語のテキスト\n";
        my $wire_bytes = '';
        my @warns;
        local $SIG{__WARN__} = sub { push @warns, @_ };
        local *Clipboard::copy = sub {
            my ($cls, $input) = @_;
            $copied = $input;
            open my $fh, '>', \$wire_bytes or die $!;
            binmode $fh, ':encoding(UTF-8)';
            print {$fh} $input;
            close $fh;
        };
        $to_return = encode('utf8', $from);

        my $got = eval { $run_clipboard->($from) };
        is($@, '', 'Japanese clipboard round-trip succeeds without exception');
        is_deeply(\@warns, [], 'no Wide character warnings during copy');
        is($copied, $from, 'Clipboard->copy receives decoded Perl characters');
        is($wire_bytes, encode('utf8', $from),
           'UTF-8 encoded pipe receives exact UTF-8 bytes without double encoding');
        is($got, $from, 'Japanese round-trip preserves text without mojibake');
    }

    # (d) Empty clipboard (undef) handled cleanly
    {
        local $_ = "hello\n";
        $to_return = undef;
        my @warns;
        local $SIG{__WARN__} = sub { push @warns, @_ };
        my $got = eval { $run_clipboard->("hello\n") };
        is($@, '', 'undef paste does not die');
        is_deeply(\@warns, [], 'undef paste emits no warnings');
        is($got, undef, 'undef paste returns undef');
    }
};

sub trap (&) {
    my $code = shift;
    eval { $code->() };
    $@;
}

subtest 'deepl command not found' => sub {
    my $empty = tempdir(CLEANUP => 1);
    local $App::Greple::xlate::opt{progress} = \0;
    local $App::Greple::xlate::deepl::method = 'deepl';
    local $ENV{PATH} = $empty;

    my $err = trap { App::Greple::xlate::deepl::deepl("hello\n") };
    like($err, qr/deepl: command not found/, 'deepl() diagnoses missing command');
    like($err, qr/pip install deepl/, 'error suggests installing deepl');

    my $err2 = trap { App::Greple::xlate::deepl::xlate("hello\n") };
    like($err2, qr/deepl: command not found/, 'xlate() diagnoses missing command');

    # A directory named "deepl" in PATH must not be treated as an executable
    mkdir "$empty/deepl" or die "mkdir: $!";
    my $err3 = trap { App::Greple::xlate::deepl::deepl("hello\n") };
    like($err3, qr/deepl: command not found/, 'directory named deepl is ignored');
};

subtest 'deepl command execution and error handling' => sub {
    my $tmpdir = tempdir(CLEANUP => 1);
    my $stub = "$tmpdir/deepl";
    open my $fh, '>', $stub or die "$stub: $!";
    print $fh <<'END_STUB';
#!/usr/bin/env perl
use strict;
use warnings;
my $mode = $ENV{DEEPL_STUB_MODE} // 'ok';
if ($mode eq 'fail') {
    print STDERR "Authorization failure, check auth_key\n";
    exit 1;
}
if ($mode eq 'silent_fail') {
    exit 2;
}
if ($mode eq 'fail_with_stdout') {
    print "some error text\n";
    print STDERR "Quota exceeded\n";
    exit 1;
}
print STDERR "stub warning\n" if $ENV{DEEPL_STUB_WARN};
my $text = $ARGV[-1] // '';
$text =~ s{(<[^>]+>)|([^<>]+)}{ defined $1 ? $1 : uc $2 }ge;
print $text;
END_STUB
    close $fh or die "close $stub: $!";
    chmod 0755, $stub or die "chmod $stub: $!";

    local $App::Greple::xlate::opt{progress} = \0;
    local $App::Greple::xlate::deepl::method = 'deepl';
    local $ENV{PATH} = "$tmpdir:$ENV{PATH}";

    {
        my @out = App::Greple::xlate::deepl::xlate("hello world\n");
        is_deeply(\@out, ["HELLO WORLD\n"], 'normal deepl translation succeeds');
    }
    {
        my $out = App::Greple::xlate::deepl::deepl("keep <m id=\"1\" /> here\n");
        is($out, "KEEP <m id=\"1\" /> HERE\n",
           'XML-wrapped translation preserves placeholder tags');
    }
    {
        local $ENV{DEEPL_STUB_WARN} = 1;
        my $errfile = "$tmpdir/stderr.log";
        my $out;
        {
            open my $olderr, '>&', \*STDERR or die "dup STDERR: $!";
            open STDERR, '>', $errfile or die "open $errfile: $!";
            $out = eval { App::Greple::xlate::deepl::deepl("warn test\n") };
            my $err = $@;
            open STDERR, '>&', $olderr or die "restore STDERR: $!";
            close $olderr;
            die $err if $err;
        }
        open my $efh, '<', $errfile or die "open $errfile: $!";
        my $stderr = do { local $/; <$efh> } // '';
        close $efh;
        is($out, "WARN TEST\n", 'translation succeeds when command warns on stderr');
        like($stderr, qr/stub warning/, 'non-fatal stderr output is forwarded');
    }
    {
        local $ENV{DEEPL_STUB_MODE} = 'fail';
        my $err = trap { App::Greple::xlate::deepl::xlate("hello\n") };
        like($err, qr/deepl failed:/, 'non-zero exit status is reported');
        like($err, qr/Authorization failure/, 'stderr from deepl is included');
    }
    {
        local $ENV{DEEPL_STUB_MODE} = 'silent_fail';
        my $err = trap { App::Greple::xlate::deepl::deepl("hello\n") };
        like($err, qr/deepl failed \(exit status 2\)/,
             'non-zero exit without stderr reports exit status');
    }
    {
        local $ENV{DEEPL_STUB_MODE} = 'fail_with_stdout';
        my $err = trap { App::Greple::xlate::deepl::xlate("hello\n") };
        like($err, qr/deepl failed:/,
             'non-zero exit with stdout still fails instead of accepting output');
        like($err, qr/Quota exceeded/, 'stderr is preserved when stdout is non-empty');
    }
};

done_testing;
