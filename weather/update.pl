#!/usr/bin/env perl
# 기상청 단기예보를 points.tsv의 지점마다 받아 앱이 읽는 파일 하나로 만든다.
# 사용: KMA_KEY=인증키 perl weather/update.pl weather.txt
# 출력 첫 줄: weather1, 첫 시각(UTC 초), 시간 수, 지점 수
# 다음 줄부터: 위도, 경도, 기온들, 체감온도들, 날씨 코드들(1시간 간격, 값이 없으면 빈칸)
# 날씨 코드: 1 맑음, 3 구름많음, 4 흐림, 11 비, 12 비/눈, 13 눈, 14 소나기
use strict;
use warnings;
use JSON::PP;
use File::Temp 'tempdir';
use Time::Local 'timegm';

my $HOURS = 48;
my $out = shift or die "출력 파일을 지정하세요\n";
my $base = $ENV{KMA_BASE} || 'https://apis.data.go.kr/1360000/VilageFcstInfoService_2.0';
my $key = $ENV{KMA_KEY} // '';
$key =~ s/\s+//g;
fail('KMA_KEY 비밀값이 없습니다') if $key eq '';
$key =~ s/([^A-Za-z0-9_.~-])/sprintf '%%%02X', ord $1/ge if $key !~ /%[0-9A-Fa-f]{2}/;

# 02시부터 3시간마다 발표한다. 올라오는 시간을 고려해 15분 여유를 둔다
my $kst = ($ENV{KMA_NOW} || time) + 9 * 3600 - 15 * 60;
my $issued = $kst - ($kst - 2 * 3600) % (3 * 3600);
my @g = gmtime $issued;
my ($date, $time) = (sprintf('%04d%02d%02d', $g[5] + 1900, $g[4] + 1, $g[3]), sprintf('%02d00', $g[2]));
my $start = $issued - 9 * 3600 + 3600;

if (!$ENV{FORCE} && open my $f, '<', $out) {
    my (undef, $have) = split /\t/, scalar(<$f>) // '';
    if (($have // 0) == $start) { print "이미 최신입니다 ($date $time)\n"; exit 0 }
}

(my $here = $0) =~ s{[^/\\]*$}{};
open my $pf, '<', "${here}points.tsv" or die "points.tsv: $!\n";
my @points = map { s/\s+$//; [split /\t/] } <$pf>;
my $dir = tempdir(CLEANUP => 1);

sub fail { print "::error::$_[0]\n"; exit 1 }
sub url { "$base/getVilageFcst?serviceKey=$key&dataType=JSON&pageNo=1&numOfRows=1000&base_date=$date&base_time=$time&nx=$_[0][0]&ny=$_[0][1]" }
sub fetch {
    my ($name, @i) = @_;
    open my $c, '>', "$dir/$name" or die $!;
    print $c qq(url = "@{[url($points[$_])]}"\noutput = "$_.json"\n) for @i;
    close $c;
    system 'curl', '-s', '--parallel', '--parallel-max', '6', '--retry', '4', '--connect-timeout', '15', '--max-time', '60', '--output-dir', $dir, '-K', "$dir/$name";
}
sub load {
    open my $f, '<:raw', "$dir/$_[0].json" or return;
    local $/;
    return eval { decode_json(scalar <$f>) };
}
sub items {
    my $d = load($_[0]) or return;
    my $r = eval { $d->{response} } or return;
    return unless ($r->{header}{resultCode} // '') eq '00';
    my $l = eval { $r->{body}{items}{item} };
    return ref $l eq 'ARRAY' && @$l ? $l : undef;
}

# 한 곳을 먼저 받아 키와 응답을 확인한다. 오류 내용에 키나 주소는 넣지 않는다
fetch('first', 0);
if (!items(0)) {
    my $d = load(0);
    my $h = ref $d eq 'HASH' ? ($d->{response}{header} || $d->{OpenAPI_ServiceResponse}{cmmMsgHeader}) : undef;
    my $why = $h ? join ' ', grep { defined } @$h{qw(resultCode resultMsg returnReasonCode errMsg)} : '응답을 읽을 수 없음';
    $why =~ s/[^A-Za-z0-9_ .-]//g if $h;
    fail("기상청 응답 오류 ($date $time): $why");
}
fetch('all', 1 .. $#points);
my @again = grep { !items($_) } 1 .. $#points;
if (@again) { sleep($ENV{KMA_BASE} ? 0 : 20); fetch('again', @again) }

sub round { sprintf '%.0f', $_[0] }
# 기상청 체감온도 식. 겨울은 바람, 여름은 습도를 반영한다
sub feels {
    my ($t, $wind, $hum) = @_;
    if (defined $wind && $t <= 10 && $wind >= 1.3) {
        my $v = ($wind * 3.6)**0.16;
        return 13.12 + 0.6215 * $t - 11.37 * $v + 0.3965 * $v * $t;
    }
    if (defined $hum && $t >= 25) {
        my $w = $t * atan2(0.151977 * sqrt($hum + 8.313659), 1) + atan2($t + $hum, 1) - atan2($hum - 1.676331, 1)
            + 0.00391838 * $hum**1.5 * atan2(0.023101 * $hum, 1) - 4.686035;
        return -0.2442 + 0.55399 * $w + 0.45535 * $t - 0.0022 * $w**2 + 0.00278 * $w * $t + 3;
    }
    return $t;
}

my @lines;
for my $i (0 .. $#points) {
    my $list = items($i) or next;
    my %v;
    for my $x (@$list) {
        next unless $x->{category} =~ /^(TMP|SKY|PTY|WSD|REH)$/ && "$x->{fcstDate}$x->{fcstTime}" =~ /^(\d{4})(\d\d)(\d\d)(\d\d)00$/;
        my $h = (timegm(0, 0, $4, $3, $2 - 1, $1) - 9 * 3600 - $start) / 3600;
        $v{$h}{$x->{category}} = $x->{fcstValue} if $x->{fcstValue} =~ /^-?\d+(\.\d+)?$/ && abs($x->{fcstValue}) < 900;
    }
    my (@t, @f, @c);
    my $n = 0;
    for my $h (0 .. $HOURS - 1) {
        my $x = $v{$h} || {};
        my $code = $x->{PTY} ? 10 + $x->{PTY} : $x->{SKY};
        my $ok = defined $x->{TMP} && defined $code;
        $n++ if $ok;
        push @t, $ok ? round($x->{TMP}) : '';
        push @f, $ok ? round(feels(@$x{qw(TMP WSD REH)})) : '';
        push @c, $ok ? $code + 0 : '';
    }
    push @lines, join("\t", @{$points[$i]}[2, 3], join(',', @t), join(',', @f), join(',', @c)) if $n >= 24;
}
s/(?<![\d.])-0(?=[,\t])/0/g for @lines;
fail(sprintf '%d곳 중 %d곳만 받았습니다. 기존 파일을 그대로 둡니다', scalar @points, scalar @lines) if @lines < @points * 0.9;
open my $o, '>:raw', "$out.new" or die $!;
print $o join("\t", 'weather1', $start, $HOURS, scalar @lines), "\n", map { "$_\n" } @lines;
close $o or die $!;
rename "$out.new", $out or die $!;
printf "%d곳, %s %s 발표\n", scalar @lines, $date, $time;
