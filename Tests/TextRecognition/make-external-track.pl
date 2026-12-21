use strict;
use warnings;

my ($input, $reference) = @ARGV;
open my $file, '<:raw', $input or die $!;
my $movie = do { local $/; <$file> };
my $alias = pack('x4 n n n', 0, 2, 0)
    . pack('C a27', 6, 'Volume') . pack('x12 C a63', 12, 'external.mov')
    . pack('x16 n n x16', 1, 1);
die 'invalid alias header length' unless length($alias) == 150;
$alias .= pack('n n', 2, length($reference)) . $reference . (length($reference) % 2 ? "\0" : '') . pack('n n', 65535, 0);
substr($alias, 4, 2) = pack('n', length($alias));
my $entry = pack('N a4 N', 12 + length($alias), 'alis', 0) . $alias;
my $replaced = 0;

sub rewrite {
    my ($atoms) = @_;
    my $result = '';
    while (length($atoms)) {
        my ($size, $type) = unpack('N a4', $atoms);
        die 'unexpected synthetic atom' unless $size >= 8 && $size <= length($atoms);
        my $body = substr(substr($atoms, 0, $size, ''), 8);
        if ($type =~ /\A(?:moov|trak|mdia|minf|dinf)\z/) {
            $body = rewrite($body);
        } elsif ($type eq 'dref') {
            $body = pack('N N', 0, 1) . $entry;
            $replaced++;
        } elsif ($type eq 'mdat') {
            $type = 'free';
            $body = "\0" x length($body);
        }
        $result .= pack('N a4', 8 + length($body), $type) . $body;
    }
    return $result;
}

my $fixture = rewrite($movie);
die 'synthetic movie must have exactly one track reference' unless $replaced == 1;
binmode STDOUT;
print $fixture;
