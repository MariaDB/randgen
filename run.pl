#!/usr/bin/perl

# Copyright (c) 2010, 2012, Oracle and/or its affiliates. All rights reserved.
# Copyright (c) 2013, Monty Program Ab.
# Copyright (c) 2019, 2025, MariaDB Corporation Ab.
# Use is subject to license terms.
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; version 2 of the License.
#
# This program is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
# General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301
# USA

########################################################################

# $0 doesn't work for us as it can be called from combinations.pl
use constant SCRIPT_NAME => 'run.pl';

sub run {
  @ARGV= @_;
  unless (defined $ENV{RQG_HOME}) {
    use File::Basename qw(dirname);
    use Cwd qw(abs_path);
    $ENV{RQG_HOME}= abs_path(dirname($0));
  }
  use lib 'lib';
  # This can cause "uninitialized" errors, but we need it in case
  # the script is called from outside the RQG basedir
  use lib "$ENV{RQG_HOME}/lib";

  use Carp;
  use Data::Dumper;
  use File::Path qw(mkpath remove_tree);
  use File::Copy;
  use Getopt::Long qw( :config pass_through );
  use POSIX;
  use strict;
  use GenUtil;
  use DBIDriver;
  use Constants;
  use GenTest::Properties;
  use GenTest::GenConfig;

  use constant RQG_DEFAULT_SCENARIO  => 'Standard';
  use constant RQG_DEFAULT_BASE_PORT => 21000;

  $Carp::Verbose= 1;
  $| = 1;

  # Fail early if there is no DBI driver, rather than after the server start
  dbi_driver();

  if (defined $ENV{RQG_HOME}) {
    # On Windows, forward slashes are used for all paths (they work for
    # Windows API, Perl and the server, and don't need escaping in SQL)
    $ENV{RQG_HOME} = win2unixPath($ENV{RQG_HOME}) if osWindows();
    $ENV{RQG_HOME} = $ENV{RQG_HOME}.'/';
  }

  use Getopt::Long;
  use Constants;
  use DBI;
  use Cwd;

  my ($help,
      $props, %scenario_options, %server_options,
      $scenario, $build_thread,
      @exit_status, $trials, $output, $force,
      $minio, $hashicorp, $sort_options
     );

  $SIG{INT}= \&group_cleaner;

  # Defaults
  $props->{user}= 'rqg';
  $props->{threads}= 1;
  $props->{queries}= 100000000;
  $props->{duration}= 300;
  $props->{seed}= 'time';
  $props->{metadata_reload}= 1;
  $props->{base_port}= RQG_DEFAULT_BASE_PORT;
  $props->{compatibility}= '999999';

  $trials= 1;
  $scenario= RQG_DEFAULT_SCENARIO;
  $sort_options= 1;

  %server_options= (
    basedir         => undef,
    basedir_gendata => undef,
    dataset         => undef,
    cnf             => undef,
    engines         => undef,
    genconfig       => undef,
    gis             => undef,
    manual_gdb      => undef,
    mysqld          => undef,
    partitions      => undef,
    perf            => undef,
    ps              => undef,
    rr              => undef,
    start_dirty     => undef,
    uhashkeys       => undef,
    valgrind        => undef,
    vcols           => undef,
    views           => undef,
  );

  say("Starting \\ \n# ".join(" \\ \n# ", @ARGV));

  # First decide if we want to sort the command-line options,
  # and threat some other options in a special way (currently
  # only threads, but can be others)
  my @threads = ();
  my $opt_result = GetOptions(
    'sort_options|sort-options!' => \$sort_options,
    'threads=i@' => \@threads,
  );
  # Given that we use pass_through, it would be some very unexpected error
  if (!$opt_result) {
    help("Error occured while reading sort_options: $!");
  }
  if (scalar(@threads)) {
    my $t = (sort { $a <=> $b } @threads)[0];
    say("Using threads value $t out of [@threads]");
    push @ARGV, "--threads=$t";
  }

  my @ARGV_saved = @ARGV;

  if ($sort_options) {
    # We want the options to be sorted on the command line so that it's easier
    # to read and modify, but we only want to sort option names, not values.
    # That is, if the command line contains --threads=8 ... --threads=1, we
    # want it to end up with the last provided 1, as customary for command
    # lines; with the straightforward sorting we had before, it would be
    # sorted to --threads=1 --threads=8 and we would have 8.
    # We won't do de-duplication now; whatever is possible will be done at
    # the next stage by GetOptions

    # Given an option string, return its "sort key": everything up to the last
    # top-level '=', i.e. with the trailing "=value" stripped off. An '=' that
    # sits inside quotes is part of the value and does NOT count as a separator.
    #   --threads=8                     -> --threads
    #   --mysqld=--innodb               -> --mysqld
    #   --mysqld=--lock-wait-timeout=30 -> --mysqld=--lock-wait-timeout
    #   --compatibility='1 2 3'         -> --compatibility
    #   --innodb  (no '=' at all)       -> --innodb
    sub optkey {
        my ($s) = @_;             # $s = the option string (first/only argument)
        my $last = -1;            # index of the last '=' found outside quotes; -1 = none yet
        my $q = '';               # the quote char we're currently inside ('' means "not in quotes")

        # Walk the string one character at a time, tracking whether we're inside quotes.
        for my $i (0 .. length($s) - 1) {
            my $c = substr($s, $i, 1);    # the character at position $i
            if ($q) {
                # Currently inside quotes: only a matching quote char closes them.
                $q = '' if $c eq $q;
            } elsif ($c eq "'" or $c eq '"') {
                # Not in quotes and we hit a quote: remember which kind opened.
                $q = $c;
            } elsif ($c eq '=') {
                # A top-level '=' (outside quotes): candidate separator. Keep the last one.
                $last = $i;
            }
        }

        # Key = text before that last '='; if there was none, the whole string is the key.
        return $last >= 0 ? substr($s, 0, $last) : $s;
    }

    # Sort @ARGV by option name (the key above), keeping the original order among
    # options that share a key (Perl's sort is stable, so duplicates stay put).
    # This is the "Schwartzian transform": read the three steps bottom-to-top.
    my @sorted =
        map  { $_->[1] }                      # 3. keep only the original string
        sort { $a->[0] cmp $b->[0] }          # 2. sort by key ('cmp' = string comparison)
        map  { [ optkey($_), $_ ] }           # 1. pair each option with its key: [key, original]
        @ARGV;
    @ARGV_saved = @sorted;
  }

  $opt_result = GetOptions(
    #
    # Server-related options
    'basedir=s' => \$server_options{basedir},
    'basedir-gendata|basedir_gendata=s' => \$server_options{basedir_gendata},
    'dataset=s' => \$server_options{dataset},
    'engines=s@' => \@{$server_options{engines}},
    'gis!'     => \$server_options{gis},
    'manual-gdb|manual_gdb' => \$server_options{manual_gdb},
    'mysqld=s@' => \@{$server_options{mysqld}},
    'partitions!'   => \$server_options{partitions},
    'perf:i' => \$server_options{perf},
    'ps_protocol|ps-protocol' => \$server_options{ps},
    'rr!' => \$server_options{rr},
    'start_dirty|start-dirty!'     => \$server_options{start_dirty},
    'unique-hash-keys|unique_hash_keys!' => \$server_options{uhashkeys},
    'valgrind:s'    => \$server_options{valgrind},
    'vcols:s'        => \$server_options{vcols},
    'views:s'        => \$server_options{views},
    #
    # General options
    'annotate_rules|annotate-rules' => \$props->{annotate_rules},
    'base-port|base_port=i' => \$props->{base_port},
    'compatibility=s' => \$props->{compatibility},
    'debug' => \$props->{debug},
    'duration=i' => \$props->{duration},
    'filters=s@'    => \@{$props->{filters}},
    'freeze_time|freeze-time' => \$props->{freeze_time},
    'genconfig=s' => \$server_options{genconfig},
    'gendatas=s@' => \@{$props->{gendatas}},
    'grammars=s@' => \@{$props->{grammars}},
    'hashicorp|with-hashicorp|with_hashicorp|vault' => \$hashicorp,
    'help' => \$help,
    'metadata_reload|metadata-reload!' => \$props->{metadata_reload},
    'minio|with-minio|with_minio' => \$minio,
    'parser=s' => \$props->{parser},
    'parser-mode|parser_mode=s' => \$props->{parser_mode},
    'queries=s' => \$props->{queries},
    'redefines=s@' => \@{$props->{redefines}},
    'reporters=s@' => \@{$props->{reporters}},
    'rows=s' => \$props->{rows},
    'scenario:s' => \$scenario,
    'seed=s' => \$props->{seed},
    'short_column_names|short-column-names!' => \$props->{short_column_names},
    'skip-gendata|skip_gendata' => \$props->{skip_gendata},
    'sqltrace:s' => \$props->{sqltrace},
    'threads=i' => \$props->{threads},
    'transformers=s@' => \@{$props->{transformers}},
    'validators=s@' => \@{$props->{validators}},
    'variators=s@' => \@{$props->{variators}},
    'vardir=s' => \$props->{vardir},
    'user=s' => \$props->{user},
    #
    # Options related to running, re-running and reproducing
    'exit_status|exit-status=s@' => \@exit_status,
    'force' => \$force,
    'output=s' => \$output,
    'trials|repeat=i' => \$trials,
  );

  # Given that we use pass_through, it would be some very unexpected error
  if (!$opt_result) {
    help("Error occured while reading options: $!");
  }

  if ($help) {
    return help();
  }

  $ENV{RQG_DEBUG} = 1 if ($props->{debug});

  if ( osWindows() && !$props->{debug} )
  {
    require Win32::API;
    my $errfunc = Win32::API->new('kernel32', 'SetErrorMode', 'I', 'I');
    my $initial_mode = $errfunc->Call(2);
    $errfunc->Call($initial_mode | 2);
  };

  #-------------------
  # Mandatory options

  unless ($props->{vardir}) {
    return help("Vardir must be defined");
  }

  #-------------------
  # Multiple-value parameters may be given as comma-separated strings.
  # Convert to proper arrays and remove duplicates

  foreach my $p (qw(engines filters gendatas grammars redefines reporters transformers validators variators)) {
    my %vals= ();
    if (exists $props->{$p}) {
      foreach my $v (@{$props->{$p}}) {
        map { $vals{$_}=1 } (split ',', $v);
      }
      $props->{$p}= [ keys %vals ];
    } elsif (exists $server_options{$p}) {
      foreach my $v (@{$server_options{$p}}) {
        map { $vals{$_}=1 } (split ',', $v);
      }
      $server_options{$p}= [ keys %vals ];
    }
  }

  #-------------------

  $props->{vardir}= win2unixPath($props->{vardir}) if osWindows();
  if (-d $props->{vardir}) {
    remove_tree($props->{vardir});
  }
  mkpath($props->{vardir});
  # On Windows, group_cleaner looks for leftover servers under vardir
  set_cleanup_root($props->{vardir});
  # copy STDOUT to another filehandle
  open (my $STDOUTOLD, '>&', STDOUT);
  open (my $STDERROLD, '>&', STDERR);

  tee_stdout($props->{vardir}."/trial.log", my $with_stderr=1);

  # Configure MinIO if it's installed and running
  # (it seems an overkill to start the server here, since it will be rarely needed)
  if ($minio) {
    # "mc rb" is allowed to fail (the bucket may not exist)
    if (system("mc alias set local http://127.0.0.1:9000 minio minioadmin")
        or (system("mc rb --force local/rqg"), 0)
        or system("mc mb local/rqg"))
    {
      sayWarning("Could not configure S3 backend");
      $ENV{S3_DOABLE}= '';
    } else {
      say("S3 backend has been configured");
      $ENV{S3_DOABLE}= '!100501';
    }
  }


  # Configure Hashicorp vault if it's installed and running
  # (again, it seems an overkill to configure it here, since it will be rarely needed)
  if ($hashicorp and osWindows()) {
    sayWarning("Hashicorp vault setup is not supported on Windows (it uses a shell script)");
    $ENV{HASHICORP_DOABLE}= '';
  } elsif ($hashicorp) {

    if (system($ENV{RQG_HOME}.'/util/setup_hashicorp.sh '.$props->{vardir}.' > '.$props->{vardir}.'/vault.log 2>&1')) {
      sayWarning("Could not configure Hashicorp vault");
      sayFile($props->{vardir}.'/vault.log');
      $ENV{HASHICORP_DOABLE}= '';
    } else {
      my @vault_lines= read_file($props->{vardir}.'/vault.token');
      $ENV{VAULT_TOKEN}= (defined $vault_lines[0] ? $vault_lines[0] : '');
      chomp $ENV{VAULT_TOKEN};
      $ENV{VAULT_ADDR}= (defined $vault_lines[-1] ? $vault_lines[-1] : '');
      chomp $ENV{VAULT_ADDR};
      say("Hashicorp vault has been configured: $ENV{VAULT_ADDR} $ENV{VAULT_TOKEN}");
      push @{$server_options{mysqld}}, "--hashicorp-key-management-vault-url=$ENV{VAULT_ADDR}/v1/mariadbtest", "--hashicorp-key-management-token=$ENV{VAULT_TOKEN}";
    }
  }

  # If duration of the perf sample is not defined, set it to 90% of test duration
  # (which may be wrong if the server is restarted etc.)
  if (defined $server_options{perf} && ! $server_options{perf}) {
    $server_options{perf}= int($props->{duration}*0.9)
  }

  # We collect common and per-server options the following way:
  # - collect allowed per-server options (serverN-xxx, where xxx is among
  #   keys of %server_specific) in a hash for each found N;
  # - for each server in the resulting hash, fill missing options
  #   (except for mysqld ones) with common values if defined;
  # - for each server in the resulting hash, construct the array of mysqld options
  #   by using the common one first (if exist), and adding server-specific
  #   (if exist) at the end of the array

  my $server_specific= { 1 => () };
  my @unknown_options;
  foreach my $o (@ARGV) {
    if ($o =~ /^--scenario-([^=]+)(?:=(.*))?$/) {
      $scenario_options{$1}= $2;
    } elsif ($o =~ /^--(?:server|srv)(\d+)-([^=]+)(?:=(.*))?$/) {
      my ($srv, $opt, $val) = ($1, $2, $3);
      $opt =~ s/-/_/g;
      if (exists $server_options{$opt}) {
        my %opts= (defined $server_specific->{$srv} ? %{$server_specific->{$srv}} : ());
        if ($opt eq 'mysqld') {
          $opts{$opt}= exists $opts{$opt} ? [ @{$opts{$opt}}, $val ] : [ $val ];
        } elsif ($opt eq 'perf' and not defined $val) {
          $opts{$opt}= int($props->{duration}*0.9);
        } else {
          $opts{$opt}= $val;
        }
        %{$server_specific->{$srv}}= %opts;
      } else {
        push @unknown_options, $o;
      }
    } else {
      push @unknown_options, $o;
    }
  }

  unless ($server_options{basedir} || $server_specific->{1}{basedir}) {
    return help("At least one basedir must be defined");
  }

  $props->{server_specific}= $server_specific;
  $props->{server_common}= \%server_options;

  if (scalar(@unknown_options)) {
    return help("Unknown options: @unknown_options");
  }

  $props->{queries} =~ s/K/000/so;
  $props->{queries} =~ s/M/000000/so;

  if ($props->{compatibility} =~ s/^es-//) {
    $props->{compatibility_es}= 1;
  }
  if ($props->{compatibility}=~ /([0-9]+)\.([0-9]+)\.([0-9]+)-([0-9]+)/) {
    $props->{compatibility}= sprintf("%02d%02d%02d",int($1),int($2),int($3));
    $props->{compatibility_es}= 1;
  } elsif ($props->{compatibility}=~ /([0-9]+)\.([0-9]+)(?:\.([0-9]+))?/) {
    $props->{compatibility}= sprintf("%02d%02d%02d",int($1),int($2),int($3||99));
  }

  if (defined $props->{parser}) {
    $props->{generator}= 'FromParser';
  }

  my $git_rev= `git -C "$ENV{RQG_HOME}" log -1 --pretty=%h`;
  if ($git_rev) {
    # Apparently git command succeeded
    chomp $git_rev;
    system("git -C \"$ENV{RQG_HOME}\" diff > \"".$props->{vardir}."/rqg.$git_rev.diff\"");
    say("RQG git revision $git_rev".((-s $props->{vardir}."/rqg.diff") ? ' with local changes' : ''));
    say("###############################################################");
  } else {
    sayWarning("Could not get RQG git revision");
  }

  if (defined $props->{sqltrace}) {
    # --sqltrace may have a string value (optional).
    # Allowed values for --sqltrace:
    my %sqltrace_legal_values = (
      'MarkErrors'    => 1  # Indicates invalid SQL statements for easier post-processing
    );

    if (length($props->{sqltrace}) > 0) {
      # A value is given, check if it is legal.
      if (not exists $sqltrace_legal_values{$props->{sqltrace}}) {
        return help("Invalid value for --sqltrace option: '$props->{sqltrace}'.\n".
             "Valid values are: [".join(', ', keys(%sqltrace_legal_values))."]. ".
             "No value means that default/plain sqltrace will be used."
            );
      }
    } else {
      # If no value is given, GetOpt will assign the value '' (empty string).
      # We interpret this as plain tracing (no marking of errors, prefixing etc.).
      # Better to use 1 instead of empty string for comparisons later.
      $props->{sqltrace} = 1;
    }
  }

  # Push the number of "worker" threads into the environment.
  # lib/GenTest/Generator/FromGrammar.pm will generate a corresponding grammar element.
  $ENV{RQG_THREADS}= $props->{threads};

  my $cp= my $class= "GenTest::Scenario::$scenario";
  $cp =~ s/::/\//g;
  require "$cp.pm";

  my $status= STATUS_OK;
  my $trial_result= 0;

  my $props_vardir_orig= $props->{vardir};
  my $props_seed_orig= $props->{seed};

  # There will be differences in logging etc. depending on whether it's
  # a normal single run (as previously by runall-new), or it is a search
  # run, either with multiple trials, or with search targets, or both

  my $search_mode= $trials > 1 || defined $output || scalar(@exit_status);

  TRIALS:
  foreach my $trial_id (1..$trials)
  {
    my @final_options= @ARGV_saved;

    my $cmd = SCRIPT_NAME . " " . join(" ", @final_options);
    $props->{seed}= time() if $props_seed_orig eq 'time';
    $cmd =~ s/--seed=\S+//g;
    $cmd.= " --seed=$props->{seed}";

    if ($trials > 1) {
      say("##########################################################");
      say("Running trial ".$trial_id."/".$trials);
      $props->{vardir}= $props_vardir_orig."/trial.${trial_id}";
      mkpath($props->{vardir});
      tee_stdout($props->{vardir}."/trial.log", my $with_stderr=1);

    }

    say("Final command line: \n$cmd");
    say("Test compatibility: ".$props->{compatibility});
    say("ASAN options: ".$ENV{ASAN_OPTIONS});

    my $config = GenTest::Properties->init($props);
    my $sc= $class->new(properties => $config, scenario_options => \%scenario_options);
    unless (defined $sc) {
      $status= STATUS_ENVIRONMENT_FAILURE;
      last;
    }
    my $res= STATUS_PERL_FAILURE;
    my $run_pid= fork();
    if ($run_pid) {
      # Parent, waiting for the test run to end
      waitpid($run_pid,0);
      $res= ($? >> 8);
    } elsif (defined $run_pid) {
      # Test runner
      $res= $sc->run();
      exit $res;
    } else {
      sayError("Could not fork for test run: $!");
    }
    $status= $res if $res > $status;
    my $resname= status2text($res);
    group_cleaner();
    if ($trials > 1) {
      copy($props->{vardir}."/trial.log",$props_vardir_orig."/trial$trial_id.log");
    }
    if ($search_mode) {
      say("Trial $trial_id ended with exit status $resname ($res)");
      my $check_result= check_for_desired_result($resname,$props->{vardir}."/trial.log", $output);
      if ($check_result) {
        $trial_result= 1;
        last TRIALS unless $force;
      }
      remove_tree($props->{vardir}) unless ($check_result || $res != STATUS_OK);
    }
  }

  say("Test run ends with exit status ".status2text($status). " ($status)\n");
  if ($search_mode) {
    say("Test runs apparently ".($trial_result ? "achieved the expected outcome" : "failed to achieve the expected outcome"));
  }

  # restore STDOUT and STDERR
  open (STDOUT, '>&', $STDOUTOLD);
  open (STDERR, '>&', $STDERROLD);

  return $status;
}

###############################################

# NOTE: subroutine returns 1 if the goal was achieved, and 0 otherwise
sub check_for_desired_result
{
  my ($resname, $output_file, $output) = @_;
  return $resname ne 'STATUS_OK' unless (defined $output || scalar(@exit_status));

  if (scalar @exit_status) {
    my $exit_status_matches= 0;
    foreach (@exit_status) {
      if ($resname eq $_) {
        $exit_status_matches= 1;
        last;
      }
    }
    unless ($exit_status_matches) {
      say("Exit status $resname is not on the list of desired status codes (@exit_status), it will be ignored");
      return 0;
    }
  }

  if ($output) {
    my @output_files= ($output_file);
    foreach my $srvnum (keys %{$props->{server_specific}}) {
      if (-e $props->{vardir}."/s${srvnum}/mysql.err") {
        push @output_files, $props->{vardir}."/s${srvnum}/mysql.err";
      }
    }
    my $output_matches= 0;
    FL:
    foreach my $f (@output_files) {
      unless (open(OUTFILE, "$f")) {
        sayError("Could not open $f for reading: $!");
        say("Cannot check if output matches the pattern, result will be ignored");
        return 0;
      }
      while (<OUTFILE>) {
        next if /(?:run\.pl.*)? --output=/; # skip the startup command, it always matches;
        if (/$output/) {
          $output_matches= 1;
          close(OUTFILE);
          last FL;
        }
      }
      close(OUTFILE);
    }
    unless ($output_matches) {
      say("Output did not match the pattern \'$output\', result will be ignored");
      return 0;
    }
  }

  # If we are here, we have achieved the goal, we just need to produce a proper log message

  my $line= "The trial achieved the expected result: exit status $resname";
  if (scalar @exit_status) {
      $line.= ", matches one of desired exit codes [@exit_status]";
  }
  if ($output) {
      $line.= ", output \'$output\' has been found";
  }
  say($line);
  return 1;
}

sub help {
    print "\n".SCRIPT_NAME.": ";
    print <<EOF
Run a complete random query generation test scenario

    Options related to the server(s):

    --basedir           : Specifies the base directory of a server
    --basedir-gendata   : Specifies the base directory of a server for original data generation.
                          It can be useful if the data is big and basedir is debug, then generating data
                          on a release build can greatly reduce execution time
    --dataset   : (optional) Specifies a previously prepared datadir
                  to be used instead of bootstrap
    --genconfig : Template for server config generation
    --mysqld    : Options passed to the server(s), in a format
                  --mysqld=--opt[=value], can be specified multiple times

    Options related to data generation:

    --engines            : Table engine(s) to use when creating tables
                           with gendata (default no ENGINE in CREATE TABLE).
                           Comma-separated list
    --gendatas           : 'simple', 'advanced', or a path to .zz template
                           or SQL file. Can be provided multiple times
    --gis                : Create GIS columns upon data generation
                           (only affects gendata=advanced).
    --partitions         : Create partitions upon data generation
                           (only affects gendata=advanced)
    --rows               : Number of rows to use for table data generation,
                           comma-separated
    --short-column-names : Use short column names in data generation
    --vcols              : Create virtual columns upon data generation
                           (only affects gendata=advanced and gendata=simple).
                           Takes optional VIRTUAL/STORED value (comma-separated)
    --views              : Create views upon data generation.
                           Takes optional algorithm value (comma-separated)

    Options related to the test flow:

    --base-port       : Start of the port range used for the servers
    --compatibility   : Server version which syntax should be compatible with,
                        in the form of x.y.z (e.g. 10.3.22) or NNNNNN (100322).
                        It is not guaranteed that all resulting queries will
                        comply with the requirement, only those which come
                        from the generation mechanisms aware of the option
    --duration        : Approximate duration of the test run in seconds.
                        Time for data generation is not included
    --filters         : Suppress queries which match given patterns.
                        Multiple filters can be provided
    --freeze_time     : Freeze time for each query so that CURRENT_TIMESTAMP
                        gives the same result for all transformers/validators
    --grammars        : Grammar file to use when generating queries
                        (can be used multiple times)
    --hashicorp       : Prepare Hashicorp vault for the test
    --help            : Print this help message and exit
    --metadata-reload : When set to ON (default), the test will be periodically
                        updating cached information about columns, tables etc.
                      : For tests which don't do any DDL it can be turned off
                        by --nometadata-reload, to avoid extra load
    --minio           : If MinIO server is running, prepare it for the test
    --parser          : Path to the server source code containing the parser
                        to be used for test flow generation
                        (mutually exclusive with --grammar)
    --parser-mode     : 'mariadb' or 'oracle'
    --ps-protocol     : Use connector's PS protocol for the test flow
    --queries         : Number of queries to execute per thread
    --redefines       : Grammar file(s) to redefine and/or add rules
                        to the given grammars
    --reporters       : Reporters to use (can be provided multiple times)
    --scenario        : Test scenario to execute
    --seed            : Initial seed for random generation
    --threads         : Number of threads for the test flow
    --transformers    : Transformers to use (turns on --validator=Transformer).
                        Can be provided multiple times
    --validators      : Validators to use. Can be provided multiple times
    --variators       : Variators to use. Can be provided multiple times
    --vardir          : Full path to the vardir (will be emptied)

    Options related to re-running and reproducing:

    exit-status : Exit status value(s) to look for in reproducing mode
    force       : Continue to full number of trials even when the desired
                  symptoms are encountered
    output      : Output to look for in reproducing mode
    trials      : Number of trials to run in reproducing mode

    Test and server debugging:

    --annotate-rules : Add to the resulting query a comment with the rule
                       name before expanding each rule.
                       Useful for debugging query generation, otherwise
                       makes the query look ugly and barely readable.
    --debug          : RQG debug mode (a lot of extra output)
    --manual-gdb     : Pause and wait for keypress after server startup
                       to allow attaching a debugger to the server process
    --perf           : Run the server under perf record, the argument is the number
                       of seconds to run perf after a server start. If not provided,
                       then 90% of duration (which may be wrong if the server is restarted)
    --rr             : Run the server under rr record
    --sqltrace       : Print all generated SQL statements.
                       Optional: Specify --sqltrace=MarkErrors to mark
                       invalid statements
    --valgrind       : Run the server under valgrind
EOF
;
    print "\n";
    if (scalar(@_)) {
      foreach (@_) {
        print STDERR "ERROR: $_\n";
      }
      print "\n";
      return STATUS_ENVIRONMENT_FAILURE;
    }
    return 0;
}

# If there are any arguments, we assume the script was launched directly,
# otherwise run(...) subroutine is called from another script
if (scalar(@ARGV)) {
  my $status= run(@ARGV);
  safe_exit($status);
}

1;
