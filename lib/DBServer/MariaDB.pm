# Copyright (c) 2010, 2012, Oracle and/or its affiliates. All rights reserved.
# Copyright (c) 2013, 2026, MariaDB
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

package DBServer::MariaDB;

@ISA = qw(DBServer);

use DBServer;
use GenUtil;
use if osWindows(), 'Win32';
use if osWindows(), 'Win32::Process';
use DBI;
use DBIDriver;

use Time::HiRes;
use POSIX qw(:DEFAULT !NULL);
use Carp;
use Data::Dumper;
use File::Basename qw(dirname);
use File::Path qw(mkpath rmtree);
use File::Copy qw(move);
use File::Glob qw(bsd_glob);
use File::Spec;
use Constants;
use Constants::MariaDBErrorCodes;
use Connection::Perl;
use GenTest::Random;

use strict;

# undef until it is known whether symbolic links can be created (see _collectPlugins)
my $symlinks_work;

use constant MYSQLD_BASEDIR => 0;
use constant MYSQLD_VARDIR => 1;
use constant MYSQLD_DATADIR => 2;
use constant MYSQLD_PORT => 3;
use constant MYSQLD_MYSQLD => 4;
use constant MYSQLD_LIBMYSQL => 5;
use constant MYSQLD_BOOT_SQL => 6;
use constant MYSQLD_STDOPTS => 7;
use constant MYSQLD_MESSAGES => 8;
use constant MYSQLD_CHARSETS => 9;
use constant MYSQLD_SERVER_OPTIONS => 10;
use constant MYSQLD_AUXPID => 11;
use constant MYSQLD_SERVERPID => 12;
use constant MYSQLD_SERVER_CONNECTION => 13;
use constant MYSQLD_METADATA_CONNECTION => 14;
use constant MYSQLD_START_DIRTY => 15;
use constant MYSQLD_VALGRIND => 16;
use constant MYSQLD_PERF => 17;
use constant MYSQLD_VERSION => 18;
use constant MYSQLD_DUMPER => 19;
use constant MYSQLD_SOURCEDIR => 20;
use constant MYSQLD_GENERAL_LOG => 21;
use constant MYSQLD_ES => 22;
use constant MYSQLD_SERVER_TYPE => 23;
use constant MYSQLD_VALGRIND_SUPPRESSION_FILE => 24;
use constant MYSQLD_TMPDIR => 25;
use constant MYSQLD_CONFIG_FILE => 27;
use constant MYSQLD_USER => 28;
use constant MYSQLD_MAJOR_VERSION => 29;
use constant MYSQLD_CLIENT_BINDIR => 30;
use constant MYSQLD_SERVER_VARIABLES => 31;
use constant MYSQLD_RR => 32;
use constant MYSLQD_CONFIG_VARIABLES => 33;
use constant MYSQLD_CLIENT => 34;
use constant MYSQLD_MANUAL_GDB => 35;
use constant MYSQLD_HOST => 36;
use constant MYSQLD_PS_PROTOCOL => 37;
use constant MYSQLD_LAST_CHECKED_MARKER => 38;
use constant MYSQLD_SETUP_DONE => 40;
use constant MYSQLD_DATASET => 41;
use constant MYSQLD_BASEDIR_GENDATA => 42;
use constant MYSQLD_MYSQLD_GENDATA => 43;
use constant MYSQLD_ID => 44;
use constant MYSQLD_RAND => 45;
use constant MYSQLD_SEED => 46;
use constant MYSQLD_INSTANCE_LOCKED => 47;

use constant MARIABACKUP => 50;
use constant TZINFO_TO_SQL => 51;
use constant MYSQLD_PLUGINDIR => 52;
use constant MYSQLD_PLUGINDIR_GENDATA => 53;

use constant MYSQLD_PID_FILE => "mysql.pid";
use constant MYSQLD_ERRORLOG_FILE => "mysql.err";
use constant MYSQLD_LOG_FILE => "mysql.log";
use constant MYSQLD_DEFAULT_PORT =>  19300;
use constant MYSQLD_MAX_SERVER_DOWNTIME => 120;

my $default_shutdown_timeout= 300;

sub new {
    my $class = shift;

    my $self = $class->SUPER::new({'basedir' => MYSQLD_BASEDIR,
                                   'basedir_gendata' => MYSQLD_BASEDIR_GENDATA,
                                   'config' => MYSQLD_CONFIG_FILE,
                                   'dataset' => MYSQLD_DATASET,
                                   'general_log' => MYSQLD_GENERAL_LOG,
                                   'host' => MYSQLD_HOST,
                                   'id' => MYSQLD_ID,
                                   'manual_gdb' => MYSQLD_MANUAL_GDB,
                                   'perf' => MYSQLD_PERF,
                                   'port' => MYSQLD_PORT,
                                   'ps' => MYSQLD_PS_PROTOCOL,
                                   'rr' => MYSQLD_RR,
                                   'seed' => MYSQLD_SEED,
                                   'server_options' => MYSQLD_SERVER_OPTIONS,
                                   'sourcedir' => MYSQLD_SOURCEDIR,
                                   'start_dirty' => MYSQLD_START_DIRTY,
                                   'valgrind' => MYSQLD_VALGRIND,
                                   'vardir' => MYSQLD_VARDIR,
                                   'user' => MYSQLD_USER},@_,
                                   );

    croak "No valgrind support on windows" if osWindows() and defined $self->[MYSQLD_VALGRIND];
    croak "No rr support on windows" if osWindows() and $self->[MYSQLD_RR];
    croak "No perf support on windows" if osWindows() and $self->[MYSQLD_PERF];
    croak "Cannot use both rr and valgrind at once" if $self->[MYSQLD_RR] and defined $self->[MYSQLD_VALGRIND];
    croak "Cannot use both rr and perf at once" if $self->[MYSQLD_RR] and defined $self->[MYSQLD_PERF];
    croak "Cannot use both valgrind and perf at once" if $self->[MYSQLD_VALGRIND] and defined $self->[MYSQLD_PERF];
    croak "Vardir is not defined for the server" unless $self->[MYSQLD_VARDIR];

    $self->[MYSQLD_BASEDIR_GENDATA]= $self->[MYSQLD_BASEDIR] unless defined $self->[MYSQLD_BASEDIR_GENDATA];

    if (osWindows()) {
        ## Use unix-style path's since that's what Perl expects...
        $self->[MYSQLD_BASEDIR] =~ s/\\/\//g;
        $self->[MYSQLD_BASEDIR_GENDATA] =~ s/\\/\//g;
        $self->[MYSQLD_VARDIR] =~ s/\\/\//g;
        $self->[MYSQLD_DATADIR] =~ s/\\/\//g;
    }

    if (not $self->_absPath($self->vardir)) {
        $self->[MYSQLD_VARDIR] = $self->basedir."/".$self->vardir;
    }

    # Default tmpdir for server.
    $self->[MYSQLD_TMPDIR] = $self->vardir."/tmp";

    $self->[MYSQLD_DATADIR] = $self->[MYSQLD_VARDIR]."/data";

    $self->[MYSQLD_MYSQLD] = $self->_find([$self->basedir],
                                          ["sql","libexec","bin","sbin"],
                                          "mysqld","mariadbd");
    unless (defined $self->[MYSQLD_MYSQLD]) {
      croak("We could not find the server binary");
    }
    $self->checkServerType($self->[MYSQLD_MYSQLD]);
    $self->fixServerOptions();


    if ($self->[MYSQLD_BASEDIR] eq $self->[MYSQLD_BASEDIR_GENDATA]) {
      $self->[MYSQLD_MYSQLD_GENDATA]= $self->[MYSQLD_MYSQLD];
    } else {
      $self->[MYSQLD_MYSQLD_GENDATA] = $self->_find([$self->[MYSQLD_BASEDIR_GENDATA]],
                                          ["sql","libexec","bin","sbin"],
                                          "mysqld","mariadbd");
    }

    $self->[MYSQLD_BOOT_SQL] = [];

    $self->[MYSQLD_DUMPER] = $self->_find([$self->basedir],
                                          ["client","bin"],
                                          "mysqldump","mariadb-dump");

    $self->[MYSQLD_CLIENT] = $self->_find([$self->basedir],
                                          ["client","bin"],
                                          "mysql","mariadb");

    $self->[MARIABACKUP]= $self->_find([$self->basedir],
                            ["client","bin","extra","extra/mariabackup"],
                            "mariabackup","mariadb-backup"
                          );

    $self->[TZINFO_TO_SQL]= $self->_find([$self->basedir],
                            ["sql","bin"],
                            "mariadb-tzinfo-to-sql","mysql_tzinfo_to_sql"
                          );

    $self->[MYSQLD_CLIENT_BINDIR] = dirname($self->[MYSQLD_DUMPER]);
    $self->[MYSQLD_HOST] = '127.0.0.1' unless $self->[MYSQLD_HOST];
    $self->[MYSQLD_RAND] = GenTest::Random->new(seed => $self->[MYSQLD_SEED]);

    ## Check for CMakestuff to get hold of source dir:

    if (not defined $self->sourcedir) {
        if (-e $self->basedir."/CMakeCache.txt") {
            open CACHE, $self->basedir."/CMakeCache.txt";
            while (<CACHE>){
                if (m/^(?:MySQL|MariaDB)_SOURCE_DIR:STATIC=(.*)$/) {
                    $self->[MYSQLD_SOURCEDIR] = $1;
                    say("Found source directory at ".$self->[MYSQLD_SOURCEDIR]);
                    last;
                }
            }
        }
    }

    ## Use valgrind suppression file if available in mysql-test path.
    if (defined $self->[MYSQLD_VALGRIND]) {
        $self->[MYSQLD_VALGRIND_SUPPRESSION_FILE] = $self->_find(defined $self->sourcedir?[$self->basedir,$self->sourcedir]:[$self->basedir],
                                                             ["share/mysql-test","mysql-test","mariadb-test"],
                                                             "valgrind.supp")
    };

    foreach my $fileref (['mysql_system_tables.sql', 'mariadb_system_tables.sql'],
                         ['mysql_performance_tables.sql', 'mariadb_performance_tables.sql'],
                         ['mysql_system_tables_data.sql', 'mariadb_system_tables_data.sql'],
                         ['fill_help_tables.sql'],
                         ['maria_add_gis_sp_bootstrap.sql'],
                         ['mysql_sys_schema.sql', 'mariadb_sys_schema.sql']
                        ) {
        my $script =
             eval { $self->_find(defined $self->sourcedir?[$self->basedir,$self->sourcedir]:[$self->basedir],
                          ["scripts","share/mysql","share"], @$fileref) };
        push(@{$self->[MYSQLD_BOOT_SQL]},$script) if $script;
    }

    $self->[MYSQLD_MESSAGES] =
       $self->_findDir(defined $self->sourcedir?[$self->basedir,$self->sourcedir]:[$self->basedir],
                       ["sql/share","share/mysql","share"], "english/errmsg.sys");

    $self->[MYSQLD_CHARSETS] =
        $self->_findDir(defined $self->sourcedir?[$self->basedir,$self->sourcedir]:[$self->basedir],
                        ["sql/share/charsets","share/mysql/charsets","share/charsets"], "Index.xml");


    $self->[MYSQLD_STDOPTS] = ["--basedir=".$self->basedir,
                               $self->_messages,
                               "--character-sets-dir=".$self->[MYSQLD_CHARSETS],
                               "--tmpdir=".$self->tmpdir];

    if ($self->[MYSQLD_START_DIRTY]) {
        say("Using existing data for server " .$self->version ." at ".$self->datadir);
        # createDatadir is not called, but the plugins must correspond to the basedir of this server object
        $self->preparePluginDirs();
    } else {
        say("Creating " . $self->version . " database at ".$self->datadir);
        if ($self->createDatadir != DBSTATUS_OK) {
            sayError("FATAL ERROR: Bootstrap failed, cannot proceed!");
            sayFile($self->vardir."/boot.log");
            return undef;
        }
    }

    return $self;
}

sub under_rr {
  return $_[0]->[MYSQLD_RR];
}

sub prng {
  return $_[0]->[MYSQLD_RAND];
}

sub basedir {
    return $_[0]->[MYSQLD_BASEDIR];
}

sub id {
  return $_[0]->[MYSQLD_ID];
}

sub sourcedir {
    return $_[0]->[MYSQLD_SOURCEDIR];
}

sub datadir {
    return $_[0]->[MYSQLD_DATADIR];
}

sub vardir {
    return $_[0]->[MYSQLD_VARDIR];
}

sub tmpdir {
    return $_[0]->[MYSQLD_TMPDIR];
}

sub port {
    my ($self) = @_;

    if (defined $self->[MYSQLD_PORT]) {
        return $self->[MYSQLD_PORT];
    } else {
        return MYSQLD_DEFAULT_PORT;
    }
}

sub user {
    return $_[0]->[MYSQLD_USER];
}

sub serverpid {
    return $_[0]->[MYSQLD_SERVERPID];
}

sub server_options {
  return $_[0]->[MYSQLD_SERVER_OPTIONS];
}

sub socketfile {
    my ($self) = @_;
    # On Windows --socket is the name of a named pipe (not used by RQG,
    # all connections are TCP), it cannot contain slashes
    return "RQGmysql.".$self->port if osWindows();
    my $socketFileName = $_[0]->vardir."/mysql.sock";
    if (length($socketFileName) >= 100) {
  $socketFileName = "/tmp/RQGmysql.".$self->port.".sock";
    }
    return $socketFileName;
}

sub pidfile {
    return $_[0]->vardir."/".MYSQLD_PID_FILE;
}

sub logfile {
    return $_[0]->vardir."/".MYSQLD_LOG_FILE;
}

sub errorlog {
    return $_[0]->vardir."/".MYSQLD_ERRORLOG_FILE;
}

sub setStartDirty {
    $_[0]->[MYSQLD_START_DIRTY] = $_[1];
}

sub valgrind_suppressionfile {
    return $_[0]->[MYSQLD_VALGRIND_SUPPRESSION_FILE] ;
}

#sub libmysqldir {
#    return $_[0]->[MYSQLD_LIBMYSQL];
#}


# Adjust server options for specific build types
sub fixServerOptions {
  my $self = shift;
  if (osWindows()) {
    # Plugin libraries are .dll on Windows
    foreach my $o (@{$self->[MYSQLD_SERVER_OPTIONS]}) {
      $o =~ s/\.so\b/.dll/g if $o =~ /^--(?:loose[-_])?plugin[-_]load(?:[-_]add)?=/;
    }
  }
  if ($self->isMSAN()) {
    sayWarning("Setting big enough thread stack in the command line options, to override possible config settings");
    my $needs_custom_stack = 1;
    for (my $i=0; $i < @{$self->[MYSQLD_SERVER_OPTIONS]}; $i++) {
      if ($self->[MYSQLD_SERVER_OPTIONS]->[$i] =~ /--thread[-_]stack=(\d+)/) {
        if ($1 < 3000000) {
          $self->[MYSQLD_SERVER_OPTIONS]->[$i] = '--thread-stack=3000000'
        }
        $needs_custom_stack = 0;
      }
    }
    if ($self->[MYSQLD_CONFIG_FILE] && $needs_custom_stack) {
      push @{$self->[MYSQLD_SERVER_OPTIONS]}, '--thread_stack=3M';
    }
  }
}

# Check the type of mysqld server.
sub checkServerType {
    my ($self, $mysqld) = @_;
    return if defined $self->[MYSQLD_SERVER_TYPE];

    my $command="\"$mysqld\" --version";
    my $result=`${\ with_msan_libs("$command 2>&1")}`;
    $self->[MYSQLD_SERVER_TYPE] = ($result =~ /debug/i ? "Debug" : "Release");

    unless (osWindows()) {
      $result=`${\ with_msan_libs("ldd $mysqld 2>&1")}`;
      if ($result =~ /libasan/i) {
        $self->[MYSQLD_SERVER_TYPE] .= '-ASAN';
      }
      if ($result =~ /libubsan/i) {
        $self->[MYSQLD_SERVER_TYPE] .= '-UBSAN';
      }
      if ($ENV{MSAN_LIBS} && $result =~ /$ENV{MSAN_LIBS}/i) {
        $self->[MYSQLD_SERVER_TYPE] .= '-MSAN';
      }
    }
}

sub isASAN {
  my $self = shift;
  return ($self->[MYSQLD_SERVER_TYPE] =~ /ASAN/);
}

sub isMSAN {
  my $self = shift;
  return ($self->[MYSQLD_SERVER_TYPE] =~ /MSAN/);
}

sub isUBSAN {
  my $self = shift;
  return ($self->[MYSQLD_SERVER_TYPE] =~ /UBSAN/);
}

sub hasDifferentServerForGendata {
  my $self= shift;
  return $self->[MYSQLD_MYSQLD] ne $self->[MYSQLD_MYSQLD_GENDATA];
}

# Plugins of the server.
#
# The server looks for plugins in <basedir>/lib/plugin by default. A build tree
# does not have it: the libraries are scattered over storage/*, plugin/*, etc.
# For such a basedir, the libraries are collected into <server vardir>/plugins
# (like MTR does for source builds in <vardir>/plugins), and the server gets
# --plugin-dir pointing at it. Every server has its own vardir (vardir/s1, vardir/s2...),
# so servers of different versions/builds do not interfere with each other.
# Symbolic links are used if they can be created, otherwise the files are copied.
# If basedir/lib/plugin exists, or if the user has set plugin-dir for the server,
# nothing is done.
sub preparePluginDirs {
  my $self= shift;
  $self->[MYSQLD_PLUGINDIR]= undef;
  $self->[MYSQLD_PLUGINDIR_GENDATA]= undef;
  # Make the method idempotent
  @{$self->[MYSQLD_STDOPTS]}= grep { $_ !~ /^--plugin-dir=/ } @{$self->[MYSQLD_STDOPTS]};

  if ($self->_hasUserPluginDir) {
    sayDebug("plugin-dir is set for the server ".$self->id." explicitly, not collecting plugins");
    return;
  }
  my $dir= _collectPlugins($self->basedir, $self->[MYSQLD_MYSQLD], $self->vardir.'/plugins');
  if (defined $dir) {
    $self->[MYSQLD_PLUGINDIR]= $dir;
    push @{$self->[MYSQLD_STDOPTS]}, "--plugin-dir=$dir";
  }
  if ($self->[MYSQLD_BASEDIR_GENDATA] ne $self->[MYSQLD_BASEDIR]) {
    # A separate server is used for data generation, with its own basedir
    my $gd_basedir= $self->[MYSQLD_BASEDIR_GENDATA];
    my $gd_dir= _collectPlugins($gd_basedir, $self->[MYSQLD_MYSQLD_GENDATA], $self->vardir.'/plugins_gendata');
    $gd_dir= "$gd_basedir/lib/plugin" if not defined $gd_dir and -d "$gd_basedir/lib/plugin";
    $self->[MYSQLD_PLUGINDIR_GENDATA]= $gd_dir;
  }
}

sub plugindir {
  return $_[0]->[MYSQLD_PLUGINDIR];
}

# plugin-dir given explicitly in the server options or in the config file
sub _hasUserPluginDir {
  my $self= shift;
  foreach my $o (@{$self->[MYSQLD_SERVER_OPTIONS] || []}) {
    return 1 if $o =~ /^--(?:loose[-_])?plugin[-_]dir(?:=|$)/;
  }
  if ($self->[MYSQLD_CONFIG_FILE] and open(my $cnf, '<', $self->[MYSQLD_CONFIG_FILE])) {
    while (<$cnf>) {
      if (/^\s*(?:loose[-_])?plugin[-_]dir\s*=/) {
        close($cnf);
        return 1;
      }
    }
    close($cnf);
  }
  return 0;
}

# Creates a symbolic link, returns 1 on success. Perl on Windows dies on symlink()
# ("The symlink function is unimplemented"), so the native mklink is tried there
# (it works with Developer Mode or with the symlink privilege)
sub _symlink {
  my ($target, $link)= @_;
  my $ok= eval { symlink($target, $link) } ? 1 : 0;
  if (not $ok and osWindows()) {
    (my $t= $target) =~ s{/}{\\}g;
    (my $l= $link) =~ s{/}{\\}g;
    system("cmd /c mklink \"$l\" \"$t\" >nul 2>&1");
    $ok= ($? == 0 ? 1 : 0);
  }
  return ($ok and -e $link) ? 1 : 0;
}

# Collects plugin libraries from the build tree under $basedir into $dest.
# Returns $dest, or undef if nothing was done (the basedir has lib/plugin, or no libraries were found)
sub _collectPlugins {
  my ($basedir, $mysqld, $dest)= @_;
  return undef if -d "$basedir/lib/plugin";

  # What MTR looks for in source builds (mariadb-test-run.pl, setup_vardir)
  (my $b= $basedir) =~ s/([\[\]{}*?~\\])/\\$1/g;
  my @files;
  if (osWindows()) {
    # With a multi-configuration generator (Visual Studio), libraries are in a configuration subdirectory
    my ($config)= (defined $mysqld ? $mysqld =~ m{[/\\](Debug|RelWithDebInfo|Release|MinSizeRel)[/\\][^/\\]+$} : ());
    my $sub= (defined $config ? "/$config" : '');
    foreach my $d ('storage/*', 'plugin/*', 'libmariadb', 'sql') {
      push @files, bsd_glob("$b/$d$sub/*.dll");
    }
  } else {
    foreach my $p ('storage/*/*.so', 'plugin/*/*.so', 'libmariadb/plugins/*/*.so', 'libmariadb/*.so', 'sql/*.so') {
      push @files, bsd_glob("$b/$p");
    }
  }
  unless (@files) {
    sayDebug("No plugin libraries found in $basedir, not creating $dest");
    return undef;
  }

  rmtree($dest) if -e $dest;
  mkpath($dest);

  unless (defined $symlinks_work) {
    my $probe= "$dest/.symlink_probe";
    $symlinks_work= _symlink(File::Spec->rel2abs($files[0]), $probe);
    unlink($probe);
    say("Plugins will be collected as ".($symlinks_work ? "symbolic links" : "copies (symbolic links cannot be created)"));
  }

  my %seen;
  my $count= 0;
  foreach my $f (@files) {
    my $name= File::Basename::basename($f);
    next if $seen{$name}++;
    my $abs= File::Spec->rel2abs($f);
    my $done= ($symlinks_work ? _symlink($abs, "$dest/$name") : 0);
    $done= File::Copy::copy($abs, "$dest/$name") unless $done;
    if ($done) {
      $count++;
    } else {
      sayWarning("Could not link or copy plugin library $abs into $dest: $!");
    }
  }
  # auth_pam needs its helper binary in <plugin-dir>/auth_pam_tool_dir
  # (MTR does this in mysql-test/suite/plugins/suite.pm)
  my $pam_tool= "$basedir/plugin/auth_pam/auth_pam_tool";
  if (-e $pam_tool) {
    my $pam_dir= "$dest/auth_pam_tool_dir";
    mkpath($pam_dir);
    my $abs= File::Spec->rel2abs($pam_tool);
    unless ($symlinks_work and _symlink($abs, "$pam_dir/auth_pam_tool")) {
      sayWarning("Could not link or copy $abs into $pam_dir: $!")
        unless File::Copy::copy($abs, "$pam_dir/auth_pam_tool");
    }
  }
  say("Collected $count plugin libraries from $basedir into $dest");
  return $dest;
}
sub generateCommand {
    my ($self, $for_gendata, @opts) = @_;

    my $binary= ($for_gendata ? $self->[MYSQLD_MYSQLD_GENDATA] : $self->[MYSQLD_MYSQLD]);
    my $basedir= ($for_gendata ? $self->[MYSQLD_BASEDIR_GENDATA] : $self->[MYSQLD_BASEDIR]);
    my $command = '"'.$binary.'"';
    my @plugin_opts= ();
    if ($for_gendata and $self->[MYSQLD_BASEDIR_GENDATA] ne $self->[MYSQLD_BASEDIR]) {
        # The standard options carry the plugin-dir of the main basedir, the gendata server needs its own
        @opts= map { [ grep { $_ !~ /^--plugin-dir=/ } @$_ ] } @opts;
        @plugin_opts= (["--plugin-dir=".$self->[MYSQLD_PLUGINDIR_GENDATA]]) if defined $self->[MYSQLD_PLUGINDIR_GENDATA];
    }
    foreach my $opt (@opts, ["--basedir=$basedir"], @plugin_opts) {
        $command .= ' '.join(' ',map{'"'.$_.'"'} @$opt);
    }
    $command =~ s/\//\\/g if osWindows();
    return $command;
}

sub startServerForGendata {
  my $self= shift;
  return $self->startServer((for_gendata => 1));
}

sub addServerOptions {
    my ($self,$opts) = @_;

    push(@{$self->[MYSQLD_SERVER_OPTIONS]}, @$opts);
}

sub printServerOptions {
    my $self = shift;
    foreach (@{$self->[MYSQLD_SERVER_OPTIONS]}) {
        say("    $_");
    }
}

sub systemSchemas {
  return ('mysql','performance_schema','information_schema','sys');
}

sub systemSchemaList {
  join ',', (map { "'$_'" } ($_[0]->systemSchemas()));
}

sub createDatadir  {
    my $self= shift;

    ## Clean old db if any
    if (-d $self->vardir) {
        rmtree($self->vardir);
    }
    ## Create database directory structure
    mkpath($self->vardir);
    mkpath($self->tmpdir);

    # The vardir has just been recreated, and the bootstrap needs plugin-dir too
    $self->preparePluginDirs();

    if ($self->[MYSQLD_DATASET]) {
      say("Using an external directory ".$self->[MYSQLD_DATASET]." instead of bootstrap");
      remove_path($self->datadir);
      return copy_dir($self->[MYSQLD_DATASET], $self->datadir);
    }

    # Otherwise do the bootstrap
    mkpath($self->datadir);

    # Before MDEV-28782 mariadb-tzinfo-to-sql doesn't work in bootstrap
    if (osWindows() and not $self->[TZINFO_TO_SQL]) {
      sayWarning("mariadb-tzinfo-to-sql was not found, time zones will not be loaded");
    }
    elsif (not ($self->_olderThan(10,6,9) && (-x $self->[TZINFO_TO_SQL]))) {
      if (open(TZ,">".$self->vardir."/tz.sql")) {
        # MDEV-33044 -- mariadb-tzinfo-to-sql does not work with INPLACE
        print TZ "SET ALTER_ALGORITHM=COPY;\n";
        close(TZ);
      } else {
        sayError("Could not open ".$self->vardir."/tz.sql for writing: $!");
        return STATUS_ENVIRONMENT_FAILURE;
      }
      system("\"$self->[TZINFO_TO_SQL]\" \"$ENV{RQG_HOME}/data/zoneinfo\" >> \"".$self->vardir."/tz.sql\"");
      unless ($? == 0) {
        sayError("Failed to run $self->[TZINFO_TO_SQL] $ENV{RQG_HOME}/data/zoneinfo");
        return STATUS_ENVIRONMENT_FAILURE;
      }
      push @{$self->[MYSQLD_BOOT_SQL]},$self->vardir."/tz.sql";
    }

    my $defaults = ($self->[MYSQLD_CONFIG_FILE] ? "--defaults-file=$self->[MYSQLD_CONFIG_FILE]" : "--no-defaults");

    ## Create boot file

    my $boot = $self->vardir."/boot.sql";
    open BOOT,">$boot";

    ## Boot database

    my $boot_options = [$defaults];
    push @$boot_options, @{$self->[MYSQLD_STDOPTS]};
    push @$boot_options, "--datadir=".$self->datadir; # Could not add to STDOPTS, because datadir could have changed


    if ($self->_olderThan(5,6,3)) {
        push(@$boot_options,"--loose-skip-innodb", "--default-storage-engine=MyISAM") ;
    } else {
        push(@$boot_options, @{$self->[MYSQLD_SERVER_OPTIONS]});
    }
    push @$boot_options, "--skip-log-bin";
    push @$boot_options, "--loose-enforce-storage-engine=";
    #push @$boot_options, "--loose-innodb-encrypt-tables=OFF";
    #push @$boot_options, "--loose-innodb-encrypt-log=OFF";
    # Set max-prepared-stmt-count to a sufficient value to facilitate bootstrap
    # even if it's otherwse set to 0 for the server
    push @$boot_options, "--max-prepared-stmt-count=1024";
    # Spider tends to hang on bootstrap (MDEV-22979)
    push @$boot_options, "--loose-disable-spider";
    # Workaround for MENT-350
    if ($self->_notOlderThan(10,4,6)) {
        push @$boot_options, "--loose-server-audit-logging=OFF";
    }
    # Workaround for MDEV-29197
    push @$boot_options, "--loose-skip-s3";
    # Don't enforce password checks
    push @$boot_options, "--loose-skip-cracklib-password-check";
    push @$boot_options, "--loose-skip-simple-password-check";
    push @$boot_options, "--loose-skip-password-reuse-check";
    # Can't be read-only
    push @$boot_options, "--loose-skip-transaction-read-only";
    push @$boot_options, "--loose-skip-read-only";
    # The options are being added in 11.5 and low values prevent timezones
    # from being loaded
    push @$boot_options, "--loose-max_tmp_session_space_usage=0";
    push @$boot_options, "--loose-max_tmp_total_space_usage=0";

	my $boot_log = $self->vardir."/boot.log";

	push @$boot_options, "--log-error=$boot_log";

    my $command;

    if (not $self->_isMySQL or $self->_olderThan(5,7,5)) {

       # Add the whole init db logic to the bootstrap script
       print BOOT "CREATE DATABASE mysql;\n";
       print BOOT "USE mysql;\n";
       foreach my $b (@{$self->[MYSQLD_BOOT_SQL]}) {
            open B,$b;
            while (<B>) { print BOOT $_;}
            close B;
        }

        push(@$boot_options,"--bootstrap") ;
        $command = $self->generateCommand(my $for_gendata=0, $boot_options);
        $command = with_msan_libs("$command < \"$boot\"");
    } else {
        push @$boot_options, "--initialize-insecure", "--init-file=$boot";
        $command = $self->generateCommand(my $for_gendata=0, $boot_options);
    }
    close BOOT;

    say("Bootstrap command: $command");
    system(with_msan_libs("$command > \"$boot_log\" 2>&1"));
    return $?;
}

sub skipTestSetup {
  $_[0]->[MYSQLD_SETUP_DONE]= 1;
}

sub testSetup {
  my $self= shift;
  unless ($self->[MYSQLD_SETUP_DONE]) {
    my $usertable= ($self->versionNumeric() gt '100400' ? 'mysql.global_priv' : 'mysql.user');

    ## Add last strokes: don't want empty users, but want the test user instead
    $self->connection->execute("SET tx_read_only=0, binlog_format=STATEMENT");
    $self->connection->execute("DELETE FROM $usertable WHERE `User` = ''");
    $self->connection->execute("FLUSH PRIVILEGES");
    $self->connection->execute("CREATE DATABASE IF NOT EXISTS transforms");
    $self->connection->execute("CREATE DATABASE IF NOT EXISTS test");
    $self->connection->execute("CREATE TABLE IF NOT EXISTS mysql.rqg_feature_registry (feature VARCHAR(64), PRIMARY KEY(feature)) ENGINE=Aria");
    if ($self->user ne 'root') {
      my $user= $self->user.'@localhost';
      $self->connection->execute("CREATE ROLE IF NOT EXISTS superadmin");
      $self->connection->execute("GRANT ALL ON *.* TO superadmin WITH GRANT OPTION");
      $self->connection->execute("CREATE ROLE IF NOT EXISTS admin");
      $self->connection->execute("GRANT ALL ON *.* TO admin WITH GRANT OPTION");
      $self->connection->execute("REVOKE READ_ONLY ADMIN ON *.* FROM admin");
      # Temporary password to work around password check plugins
      $self->connection->execute("CREATE USER IF NOT EXISTS $user IDENTIFIED BY 'pqg8dnw.TUT_dhj7pcv' PASSWORD EXPIRE NEVER");
      $self->connection->execute("GRANT /*!100502 BINLOG ADMIN, BINLOG MONITOR, BINLOG REPLAY, CONNECTION ADMIN, FEDERATED ADMIN, ".
                                  "REPLICATION MASTER ADMIN, REPLICATION REPLICA, REPLICATION SLAVE ADMIN, SET USER, */ ".
                        "/*!100509 REPLICA MONITOR, */ ".
                  "CREATE USER, FILE, PROCESS, RELOAD, REPLICATION CLIENT, SHOW DATABASES, SHUTDOWN, SUPER ON *.* TO $user");
      $self->connection->execute("GRANT CREATE, SELECT ON *.* TO $user");
      $self->connection->execute("GRANT ALL ON test.* TO $user");
      $self->connection->execute("GRANT ALL ON transforms.* TO $user");
      $self->connection->execute("GRANT ALL ON mysql.rqg_feature_registry TO $user");
      $self->connection->execute("GRANT INSERT, UPDATE, DELETE ON performance_schema.* TO $user");
      $self->connection->execute("GRANT EXECUTE ON sys.* TO $user");
      if ($usertable eq 'mysql.global_priv') {
        $self->connection->execute("UPDATE mysql.global_priv SET Priv = JSON_REPLACE(Priv,'\$.authentication_string','') WHERE User = '".$self->user."'");
        $self->connection->execute("UPDATE mysql.global_priv SET Priv = JSON_INSERT(Priv, '\$.password_lifetime', 0) WHERE user in('".$self->user."', 'root')");
      } else {
        $self->connection->execute("UPDATE mysql.user SET PASSWORD='' WHERE User = '".$self->user."'");
      }
      $self->connection->execute("DELETE FROM mysql.roles_mapping WHERE Role = 'admin'");
      $self->connection->execute("INSERT INTO mysql.roles_mapping VALUES ('localhost','".$self->user."','admin','Y')");
      $self->connection->execute("INSERT INTO mysql.roles_mapping VALUES ('localhost','".$self->user."','superadmin','Y')");
      $self->connection->execute("FLUSH PRIVILEGES");
      $self->connection->execute("SET binlog_format=DEFAULT");
    }
    $self->[MYSQLD_SETUP_DONE]= 1;
  }
}


sub startServer {
    my ($self, %args) = @_;
    my $repair_log_tables= $args{repair_log_tables} || 0;
    my $for_gendata= $args{for_gendata} || 0;

  my @defaults = ($self->[MYSQLD_CONFIG_FILE] ? ("--defaults-group-suffix=.runtime", "--defaults-file=$self->[MYSQLD_CONFIG_FILE]") : ("--no-defaults"));

    my ($v1,$v2,@rest) = $self->versionNumbers;
    my $v = $v1*1000+$v2;
    my $errorlog = $self->vardir."/".MYSQLD_ERRORLOG_FILE;

    my $command = $self->generateCommand($for_gendata, [@defaults],
                                         $self->[MYSQLD_STDOPTS],
                                         ["--core-file",
                                          "--skip-stack-trace", # disable post-mortem for error log -- forking for addr2line etc.
                                          "--datadir=".$self->datadir,  # Could not add to STDOPTS, because datadir could have changed
                                          "--log-error=".$errorlog,
                                          "--port=".$self->port,
                                          "--socket=".$self->socketfile,
                                          "--pid-file=".$self->pidfile],
                                         $self->_logOptions);
    my @extra_opts= ( '--max-allowed-packet=1G', # Allow loading bigger blobs
                      '--loose-innodb-ft-min-token-size=10', # Workaround for MDEV-25324
                      '--secure-file-priv=', # Make sure that LOAD_FILE and such works
                      '--loose-debug-assert-on-not-freed-memory='.($self->isASAN() ? 0 : 1),
                      (defined $self->[MYSQLD_SERVER_OPTIONS] ? @{$self->[MYSQLD_SERVER_OPTIONS]} : ())
                    );

    say("Final startup options for server on port ".$self->port.":\n".
      join(' ', @extra_opts));
    say("Final options for server on port ".$self->port.", MTR style:\n".
      join(' ', map {'--mysqld='.$_} @extra_opts));

    $command = $command." ".join(' ',@extra_opts);

    # If we don't remove the existing pidfile,
    # the server will be considered started too early, and further flow can fail
    unlink($self->pidfile);
    $self->[MYSQLD_SERVERPID]= undef;

    # In seconds, timeout for the server to start updating error log
    # (to write "Starting MariaDB..." or "starting as process" record)
    # after the server startup command has been launched
    my $start_wait_timeout= 30;

    # In seconds, timeout for the server to create pid file
    # after it has started updating the error log
    # (before the server is considered hanging)
    my $startup_timeout= 600;

    if ($self->[MYSQLD_RR]) {
        $command = "rr record -h --output-trace-dir=".$self->vardir."/rr_profile_".time()." ".$command;
    }

    elsif (defined $self->[MYSQLD_VALGRIND]) {
        my $val_opt ="";
        $start_wait_timeout= 60;
        $startup_timeout= MYSQLD_MAX_SERVER_DOWNTIME * 10;
        if ($self->[MYSQLD_VALGRIND]) {
            $val_opt = $self->[MYSQLD_VALGRIND];
        }
        $command = "valgrind --time-stamp=yes --leak-check=yes --suppressions=".$self->valgrind_suppressionfile." ".$val_opt." ".$command;

    }
    elsif ($ENV{MSAN_LIBS}) {
        $start_wait_timeout= 60;
        $startup_timeout= MYSQLD_MAX_SERVER_DOWNTIME * 10;
    }
    $self->printInfo;

    my $errlog_last_update_time= (stat($errorlog))[9] || 0;
    my $number_of_previous_starts= 0;
    if (-f $errorlog) {
      ($number_of_previous_starts)= _server_starts_in_errorlog($errorlog);
    }
    say("Starting server ".$self->version.": $command");

    if (osWindows()) {
      # There is no real fork on Windows (it is emulated with threads,
      # and an exec'ed process would hold the emulated child until it exits),
      # so the server is started as a separate process directly
      $self->[MYSQLD_AUXPID]= _spawnWindowsProcess($command);
      return STATUS_SERVER_STARTUP_FAILURE unless $self->[MYSQLD_AUXPID];
    } else {
      $self->[MYSQLD_AUXPID] = fork();
    }
    if ($self->[MYSQLD_AUXPID]) {

        my $wait_time = 0.5;
        my $waits= 0;
        my $pid= undef;
        my $wait_end= time() + $start_wait_timeout;

        # After we've launched server startup, we'll wait for max $start_wait_timeout seconds
        # for the server to start updating the error log or to create a pid file
        while (time() < $wait_end) {
          Time::HiRes::sleep($wait_time);
          sayDebug("Waiting for PID file or PID in the log file");
          if (-f $self->pidfile) {
            $pid= get_pid_from_file($self->pidfile);
            say("PID file has been created and contains $pid");
            last;
          }
          my $update_time= (stat($errorlog))[9] || 0;
          if ($update_time > $errlog_last_update_time) {
            $errlog_last_update_time= $update_time;
            my ($number_of_starts, $last_pid)= _server_starts_in_errorlog($errorlog);
            if ($number_of_starts > $number_of_previous_starts) {
              $pid= $last_pid;
              if ($pid and $pid =~ /^\d+$/) {
                say("Pid file " . $self->pidfile . " does not exist and timeout hasn't passed yet, but the error log has already been updated and contains pid $pid");
                last;
              } elsif ($pid) {
                sayWarning("Pid was detected wrongly: '$pid', discarding");
                $pid= undef;
              }
            }
          }
        }

        # We can be here because either
        # - the server has created PID file,
        # - or the server has written PID in the error log or in the pid file and we have detected it;
        # - or the server hasn't written the "Starting" line in the error log and timeout for doing it has exceeded

        # Undefined pid means the latter case, which is probably hopeless --
        # either it died before writing "Starting", or it didn't even attempt to start, or it's a wrong log
        if (!$pid) {
            sayError("Server has not started written a starting line into the error log $errorlog within $start_wait_timeout sec. timeout, and has not created pid file");
            sayFile($errorlog);
            return STATUS_SERVER_STARTUP_FAILURE;
        }

        # If the server has written a starting line in the log, we should see whether that process is still alive
        unless (isPidRunning($pid)) {
          sayError("Server attempted to start with pid $pid, but the process no longer exists");
          sayFile($errorlog);
          return STATUS_SERVER_STARTUP_FAILURE;
        }

        # If the process is still alive, but the pid file is not created yet,
        # the server is probably undergoing a lengthy startup, e.g. doing recovery.
        # We need to wait for PID file to be created

        $wait_end= time() + $startup_timeout;
        while ((! -f $self->pidfile()) and isPidRunning($pid) and time() < $wait_end) {
          sayDebug("Waiting for PID file ".$self->pidfile()." to be created");
          sleep 1;
        }

        if (! isPidRunning($pid)) {
          sayError("Server with pid $pid died before it finished startup");
          sayFile($errorlog);
          return STATUS_SERVER_STARTUP_FAILURE;
        }

        if (! -f $self->pidfile()) {
          sayError("Server with pid $pid hasn't created PID file ".$self->pidfile()." and the timeout has exceeded, it is probably hanging");
          sayFile($errorlog);
          # Try to generate a coredump
          $self->kill('SEGV');
          return STATUS_SERVER_STARTUP_FAILURE;
        }

        # If we are here, the server has created a PID file and is still alive

        $self->[MYSQLD_SERVERPID] = int($pid);
        say("Server started with PID ".$self->[MYSQLD_SERVERPID]);
    } else {
        exec(with_msan_libs("$command 2>&1")) || croak("Could not start mysql server");
    }

    my $started= $self->waitForServerToStart();
    if ($started) {
        if ($repair_log_tables) {
          $self->connection->execute("SET STATEMENT tx_read_only=0 FOR REPAIR TABLE mysql.general_log, mysql.slow_log");
        }
        $self->testSetup();
        $self->serverVariables();
        if ($self->[MYSQLD_MANUAL_GDB]) {
          say("Pausing test to allow attaching debuggers etc. to the server process ".$self->[MYSQLD_SERVERPID].".");
          say("Press ENTER to continue the test run...");
          my $keypress = <STDIN>;
        }
        elsif ($self->[MYSQLD_PERF]) {
          my $perf_command= "perf record -o ".$self->vardir."/perf_data_".time()."_".$self->[MYSQLD_SERVERPID]." -p ".$self->[MYSQLD_SERVERPID]." -- sleep ".$self->[MYSQLD_PERF];
          say("Starting perf: $perf_command");
          system("$perf_command &");
        }
        return DBSTATUS_OK;
    } else {
        return STATUS_SERVER_STARTUP_FAILURE;
    }
}

sub kill {
    my ($self, $signal, $timeout) = @_;
    $signal= 'KILL' unless defined $signal;
    $timeout= $default_shutdown_timeout unless defined $timeout;

    my $pidfile= $self->pidfile;

    if (not defined $self->serverpid and -f $pidfile) {
        $self->[MYSQLD_SERVERPID]= get_pid_from_file($self->pidfile);
    }

    if (defined $self->serverpid and $self->serverpid =~ /^\d+$/) {
        if (($signal eq 'TERM') or ($signal eq '15')) {
          $self->addErrorLogMarker('SHUTDOWN_'.time());
        } elsif ($signal ne '0') {
          $self->addErrorLogMarker('KILL_'.time().'_'.$signal);
        }
        if (osWindows() and $signal ne '0') {
          # On Windows any signal (except for 0) terminates the process
          # immediately, so for TERM a normal shutdown is requested via SQL
          if (($signal eq 'TERM') or ($signal eq '15')) {
            $self->_shutdownViaSQL();
          } else {
            unless ($signal eq 'KILL' or $signal eq '9') {
              sayWarning("Signal $signal is not supported on Windows, the server process will be terminated");
            }
            kill 'KILL' => $self->serverpid;
          }
        } else {
          kill $signal => $self->serverpid;
        }
        my $sleep_time= 0.2;
        my $waits = int($timeout / $sleep_time);
        while ($self->running && $waits) {
            Time::HiRes::sleep($sleep_time);
            $waits--;
        }
        unless ($waits) {
            sayError("Unable to kill process ".$self->serverpid);
            return STATUS_SERVER_SHUTDOWN_FAILURE;
        } else {
            say("Killed process ".$self->serverpid." with $signal");
            return STATUS_OK;
        }
    }

    # clean up when the server is not alive.
    unlink $self->socketfile if -e $self->socketfile;
    unlink $self->pidfile if -e $self->pidfile;
    $self->[MYSQLD_SERVERPID]= undef;
    return ($self->running ? DBSTATUS_FAILURE : DBSTATUS_OK);
}

sub backtrace {
  my $self= shift;
  return $self->_backtraceWindows() if osWindows();
  my $bt_file= $self->vardir.'/../threads_pid_'.$self->id.'_'.$self->serverpid.'_'.(strftime("%Y%m%d%H%M%S", localtime)).'.txt';
  my $cmd = 'gdb --batch --se='.$self->binary.' -p '.$self->serverpid.' --command=util/backtrace-all.gdb >'.$bt_file;
  say("Running $cmd");
  if (system($cmd)) {
    say("Stack trace from the server ".$self->id.", pid ".$self->serverpid." stored as $bt_file");
    return $bt_file;
  } else {
    sayError("Failed to store stack trace from the server ".$self->id.", process ".$self->serverpid);
    return undef;
  }
}

sub upgradeDb {
  my $self= shift;

  my $mysql_upgrade= $self->_find([$self->basedir],
                                        ["client","bin"],
                                        "mysql_upgrade","mariadb-upgrade");
  my $upgrade_command=
    '"'.$mysql_upgrade.'" --host='.$self->host.' --port='.$self->port.' -uroot';
  my $upgrade_log= $self->datadir.'/mysql_upgrade.log';
  say("Running mysql_upgrade:\n  $upgrade_command");
  my $res= system(with_msan_libs("$upgrade_command > $upgrade_log 2>&1"));
  if ($res == DBSTATUS_OK) {
    # mysql_upgrade can return exit code 0 even if user tables are corrupt,
    # so we don't trust the exit code, we should also check the actual output
    if (open(UPGRADE_LOG, "$upgrade_log")) {
     OUTER_READ:
      while (<UPGRADE_LOG>) {
        # For now we will only check 'Repairing tables' section,
        # and if there are any errors, we'll consider it a failure
        next unless /Repairing tables/;
        while (<UPGRADE_LOG>) {
          if (/^\s*Error/) {
            $res= DBSTATUS_FAILURE;
            sayError("Found errors in mysql_upgrade output");
            sayFile("$upgrade_log");
            last OUTER_READ;
          }
        }
      }
      close (UPGRADE_LOG);
    } else {
      sayError("Could not find $upgrade_log");
      $res= DBSTATUS_FAILURE;
    }
  } else {
    sayError("mysql_upgrade returned non-okay status");
    sayFile($upgrade_log) if (-e $upgrade_log);
  }
  return $res;
}

sub dumper {
    return $_[0]->[MYSQLD_DUMPER];
}

sub client {
  return $_[0]->[MYSQLD_CLIENT];
}

sub mariabackup {
  return $_[0]->[MARIABACKUP];
}

sub lock_instance {
  my $self = shift;
  if ($self->[MYSQLD_INSTANCE_LOCKED]) {
    return STATUS_OK;
  }
  say("Locking the instance for administrative operation");
  my $conn = $self->connection();
  return STATUS_SERVER_UNAVAILABLE unless ($conn);
  $conn->execute("SET max_statement_time= 0, lock_wait_timeout= 3600");
  if ($conn->err) {
    sayError("Failed to set variables: ".$conn->print_error());
    return STATUS_INTERNAL_ERROR;
  }
  $conn->execute("FLUSH TABLES WITH READ LOCK");
  if ($conn->err) {
    sayError("Failed to FTWRL-ock tables: ".$conn->print_error());
    return STATUS_INTERNAL_ERROR;
  }
  $conn->execute("SET GLOBAL read_only = 1");
  if ($conn->err) {
    sayError("Failed to set global read-only: ".$conn->print_error());
    return STATUS_INTERNAL_ERROR;
  }
  $conn->execute("UNLOCK TABLES");
  if ($conn->err) {
    sayError("Failed to unlock tables after setting read-only: ".$conn->print_error());
    return STATUS_INTERNAL_ERROR;
  }
  $conn->execute("SET SESSION TRANSACTION READ WRITE");
  # In case it was set to READ ONLY before
  if ($conn->err) {
    sayError("Failed to set session transaction to read-write: ".$conn->print_error());
    return STATUS_INTERNAL_ERROR;
  }
  $self->[MYSQLD_INSTANCE_LOCKED] = 1;
  return STATUS_OK;
}

sub unlock_instance {
  my $self = shift;
  if (!$self->[MYSQLD_INSTANCE_LOCKED]) {
    return STATUS_OK;
  }
  say("Unlocking the instance");
  my $conn = $self->connection();
  return STATUS_SERVER_UNAVAILABLE unless ($conn);
  $conn->execute("SET GLOBAL read_only = 0");
  if ($conn->err) {
    sayError("Failed to unset global read-only: ".$conn->print_error());
    return STATUS_INTERNAL_ERROR;
  }
  $self->[MYSQLD_INSTANCE_LOCKED] = 0;
  return STATUS_OK;
}

sub drop_broken {
  my $self= shift;
  say("Checking view and merge table consistency");
  unless ($self->[MYSQLD_INSTANCE_LOCKED]) {
    sayError("Instance must be locked for dropping broken tables/views");
    return STATUS_INTERNAL_ERROR;
  }
  my $conn= $self->connection();
  while (1) {
    my $broken= $conn->query("select * from information_schema.tables where table_comment like '%is differently defined or of non-MyISAM type or%' or table_comment like '%references invalid table(s) or column(s) or function(s) or definer/invoker of view lack rights to use them' or table_comment like 'Table % is differently defined or of non-MyISAM type or%' or table_comment like 'The foreign data source you are trying to reference does not exist%' or table_comment like 'An infinite loop is detected when opening table%' or table_comment like 'Remote table%is not found'");
    if ($conn->err == 1146) {
      sayWarning("Got error 1146 upon reading from I_S, going through tables one by one");
      # Workaround for MDEV-39196 -- we will have to go through tables one by one
      # to find the guilty one(s)
      my $tables = $conn->query("select table_schema, table_name from information_schema.tables");
      foreach my $t (@$tables) {
        $conn->query("select * from information_schema.tables where table_schema = '$t->[0]' and table_name = '$t->[1]'");
        if ($conn->err == 1146) {
          sayWarning("Table $t->[0].$t->[1] is broken, query from I_S returns 1146. Dropping it").
          $conn->execute("DROP TABLE $t->[0].$t->[1]");
          if ($conn->err) {
            sayWarning("Failed to drop table $t->[0].$t->[1]");
          }
        }
      }
    } elsif ($conn->err) {
      sayError("Got unexpected error upon reading from I_S: ".$conn->print_error);
      return DBSTATUS_FAILURE;
    } else {
      last unless ($broken && scalar(@$broken));
      # If we don't succeed to drop anything in a round, we'll give up
      my $count= 0;
      foreach my $vt (@$broken) {
        my $fullname= '`'.$vt->[1].'`.`'.$vt->[2].'`';
        my $type= ($vt->[3] eq 'VIEW' ? 'view' : 'table');
        my $err= $vt->[20];
        sayWarning("Error $err for $type $fullname, dropping");
        $conn->execute("DROP $type $fullname");
        if ($conn->err) {
          sayWarning("Failed to drop $type $fullname: ".$conn->print_error);
        } else {
          $count++;
        }
      }
      if ($count == 0) {
        sayError("Couldn't drop any of ".scalar(@$broken)." broken objects, giving up");
        return DBSTATUS_FAILURE;
      }
    }
  }
  return DBSTATUS_OK;
}

# dumpdb is performed in two modes.
# One is for comparison. In this case certain objects are disabled,
# data and schema are dumped separately, and data is sorted.
# Another one is for restoring the dump. In this case a "normal"
# dump is perfomed, all together

sub dumpdb {
    my ($self,$database,$file,$for_restoring,$options) = @_;
    unless ($self->lock_instance() == STATUS_OK) {
      sayError("Failed to lock instance for dumpdb");
      return STATUS_INTERNAL_ERROR;
    }
    if ($self->drop_broken() != DBSTATUS_OK) {
      return DBSTATUS_FAILURE;
    }
    my $conn= $self->connection();
    if ($for_restoring) {
      # Workaround for MDEV-29954 and many more
      # (unique hash keys are so broken that we cannot hope that the dump
      # will be restorable, e.g. they may contain non-unique values)
      my $uniq_hashes= $conn->query("SELECT DISTINCT CONCAT(constr.table_schema,'.',constr.table_name), constr.CONSTRAINT_NAME FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS constr JOIN INFORMATION_SCHEMA.STATISTICS stat ON ( constr.TABLE_SCHEMA = stat.TABLE_SCHEMA AND constr.TABLE_NAME = stat.TABLE_NAME AND constr.CONSTRAINT_NAME = stat.INDEX_NAME) JOIN INFORMATION_SCHEMA.COLUMNS cols ON ( stat.TABLE_SCHEMA = cols.TABLE_SCHEMA AND stat.TABLE_NAME = cols.TABLE_NAME AND stat.COLUMN_NAME = cols.COLUMN_NAME ) where constr.CONSTRAINT_TYPE = 'UNIQUE' AND stat.INDEX_TYPE = 'HASH' AND cols.DATA_TYPE in ('varchar','varbinary','tinyblob','mediumblob','blob','longblob','tinytext','mediumtext','text','longtext')");
      foreach my $uh (@$uniq_hashes) {
        $conn->execute("alter table $uh->[0] drop key $uh->[1]");
      }
      # Workaround for MDEV-29936 (ENUM with invalid values cause problems)
      my $enums= $conn->query(
        "select table_schema, table_name, column_name from information_schema.columns ".
        "where table_schema not in ('information_schema','performance_schema') ".
        "and column_type like 'enum%'"
      );
      foreach my $e (@$enums) {
        $conn->execute("delete ignore from $e->[0].$e->[1] where $e->[2] = 0 /* dropping enums with invalid values */");
      }
      # Workaround for MDEV-29941 (spatial columns in primary keys cause problems)
      # We can't just drop PK because it may also contain auto-increment columns.
      # And we can't just drop the spatial column because it's not allowed when it participates in PK.
      # So we will first find out if there are other columns in PK. If not, we'll just drop the PK.
      # Otherwise, we'll try to re-create it but without the spatial column.
      # POINT is not affected
      my $spatial_pk= $conn->query(
        "select table_schema, table_name, column_name from information_schema.columns ".
        "where column_type in ('linestring','polygon','multipoint','multilinestring','multipolygon','geometrycollection','geometry') and column_key = 'PRI'"
      );
      foreach my $c (@$spatial_pk) {
        my $pk= $conn->get_row(
          "select group_concat(if(sub_part is not null,concat(column_name,'(',sub_part,')'),column_name)) from information_schema.statistics ".
          "where table_schema = '$c->[0]' and table_name = '$c->[1]' and index_name = 'PRIMARY' and column_name != '$c->[2]' order by seq_in_index"
        );
        if ($pk and ref $pk eq 'ARRAY' and $pk->[0] ne '') {
          $conn->execute("alter ignore table $c->[0].$c->[1] drop primary key, add primary key (".$pk->[0].") /* re-creating primary key containing spatial columns */");
        } else {
          $conn->execute("alter ignore table $c->[0].$c->[1] drop primary key /* dropping primary key containing spatial columns */");
        }
      }
      # Workaround for MDEV-30296 (triggers on MERGE tables may cause problems);
      my $merge_triggers= $conn->get_column(
        "select concat(trigger_schema,'.',trigger_name) from information_schema.triggers tr join information_schema.tables tb ".
        "on (trigger_schema = table_schema and event_object_table = table_name) ".
        "where engine='MRG_MyISAM'"
      );
      foreach my $t (@$merge_triggers) {
        $conn->execute("drop trigger $t");
      }
      # Workaround for MDEV-40747 (DISABLED flag)
      my $disabled= $conn->query(
        "select distinct table_schema, table_name from information_schema.statistics ".
        "where table_schema not in ('information_schema','performance_schema') ".
        "and comment like '%disabled%'"
      );
      foreach my $e (@$disabled) {
        $conn->execute("alter table $e->[0].$e->[1] enable keys /* enabling keys before dump */");
      }
    } # End of $for_restoring

    my $databases= '--all-databases';
    if ($database && scalar(@$database) > 1) {
      $databases= "--databases @$database";
    } elsif ($database) {
      $databases= "$database->[0]";
    }
    my $dump_command= '"'.$self->dumper.'" --skip-dump-date --flush-privileges -uroot --host='.$self->host.' --port='.$self->port.' --hex-blob '.$databases;
    unless ($for_restoring) {
      my @heap_tables= @{$conn->get_column(
          "select concat(table_schema,'.',table_name) from ".
          "information_schema.tables where engine='MEMORY' and table_schema not in (".$self->systemSchemaList().")"
        )
      };
      my $skip_heap_tables= join ' ', map {'--ignore-table-data='.$_} @heap_tables;
      $dump_command.= " --compact --order-by-primary --skip-extended-insert --no-create-info --skip-triggers $skip_heap_tables";
    }
    $dump_command.= " $options";

    # In case previous actions were under autocommit=off
    $self->connection->execute("COMMIT");

    say("Dumping server ".$self->version.($for_restoring ? " for restoring":" data for comparison")." on port ".$self->port);
    say($dump_command);
    my $dump_result;
    if ($for_restoring) {
      $dump_result= system(with_msan_libs("$dump_command 2>&1 1>$file"));
    } else {
      # Sorting is done in Perl rather than via "| sort", for portability.
      # As before, the result is the status of sorting, not of the dump
      # (with a pipe, the status of the dump was not visible)
      if (system(with_msan_libs("$dump_command 1>$file.unsorted"))) {
        sayWarning("Dump command returned non-zero exit code ".($? >> 8));
      }
      $dump_result= sort_file("$file.unsorted", $file);
      unlink("$file.unsorted");
    }
    unless ($self->unlock_instance() == STATUS_OK) {
      sayError("Failed to unlock instance after dumping");
      return STATUS_INTERNAL_ERROR;
    }
    return $dump_result;
}

# dumpSchema is only performed for comparison

sub dumpSchema {
    my ($self,$database, $file) = @_;

    unless ($self->lock_instance() == STATUS_OK) {
      sayError("Failed to lock instance for dumpSchema");
      return STATUS_INTERNAL_ERROR;
    }
    if ($self->drop_broken() != DBSTATUS_OK) {
      return DBSTATUS_FAILURE;
    }

    my $databases= '--all-databases --add-drop-database';
    if ($database && scalar(@$database) > 1) {
      $databases= "--databases @$database";
    } elsif ($database) {
      $databases= "$database->[0]";
    }

    my $dump_command = '"'.$self->dumper.'"'.
                             "  --skip-dump-date --compact --no-tablespaces".
                             " --no-data --host=".$self->host.
                             " -uroot".
                             " --port=".$self->port.
                             " $databases";
    say($dump_command);
    my $dump_result = system(with_msan_libs("$dump_command 2>&1 1>$file"));
    if ($dump_result != 0) {
      # MDEV-28577: There can be Federated tables with virtual columns, they make mysqldump fail

      my $vcol_tables= $self->connection->query(
          "SELECT DISTINCT CONCAT(ist.TABLE_SCHEMA,'.',ist.TABLE_NAME), ist.ENGINE ".
          "FROM INFORMATION_SCHEMA.TABLES ist JOIN INFORMATION_SCHEMA.COLUMNS isc ON (ist.TABLE_SCHEMA = isc.TABLE_SCHEMA AND ist.TABLE_NAME = isc.TABLE_NAME) ".
          "WHERE IS_GENERATED = 'ALWAYS'"
        );

      my $retry= 0;
      foreach my $t (@$vcol_tables) {
        if ($t->[1] eq 'FEDERATED') {
          say("Dropping Federated table $t->[0] as it has virtual columns");
          if ($self->connection->execute("DROP TABLE $t->[0]")) {
            $retry= 1;
          } else {
            $retry= 0;
            sayError("Failed to drop Federated table $t->[0] which contains virtual columns, mysqldump won't succeed: ".$self->connection->print_error);
            last;
          }
        }
      }

      if ($retry) {
        say("Retrying mysqldump after dropping broken Federated tables");
        return $self->dumpSchema($database, $file);
      }

      sayError("Dump failed, trying to collect some information");
      system(with_msan_libs('"'.$self->client.'" -uroot --protocol=tcp --port='.$self->port.' -e '.shell_quote('SHOW FULL PROCESSLIST')));
      system(with_msan_libs('"'.$self->client.'" -uroot --protocol=tcp --port='.$self->port.' -e '.shell_quote('SELECT * FROM INFORMATION_SCHEMA.METADATA_LOCK_INFO')));
    }
    unless ($self->unlock_instance() == STATUS_OK) {
      sayError("Failed to unlock instance after dumping schema");
      return STATUS_INTERNAL_ERROR;
    }
    return $dump_result;
}

# There are some known expected differences in dump structure between
# older and newer versions.
# We need to "normalize" the dumps to avoid false positives while comparing them.
# Optionally, we can also remove AUTOINCREMENT=N clauses.
# The old file is stored in <filename_orig>.
sub normalizeDump {
  my ($self, $file, $remove_autoincs)= @_;
  if ($remove_autoincs) {
    say("normalizeDump removes AUTO_INCREMENT clauses from table definitions");
    move($file, $file.'.tmp1');
    open(DUMP1,$file.'.tmp1');
    open(DUMP2,">$file");
    while (<DUMP1>) {
      if (s/ AUTO_INCREMENT=\d+//) {};
      print DUMP2 $_;
    }
    close(DUMP1);
    close(DUMP2);
  }
  # MDEV-29001
  say("normalizeDump patches absent DEFAULT NULL clauses (workaround for MDEV-29001)");
  move($file, $file.'.tmp2');
  open(DUMP1,$file.'.tmp2');
  open(DUMP2,">$file");
  while (<DUMP1>) {
    # -  `col_date_nokey` date,
    # +  `col_date_nokey` date DEFAULT NULL,
    # etc.
    if (/^(\s+\`.*?\`\s+\w+(?:\(\d+\))?.*?)(,?)$/) {
      my $def= $1;
      my $last= $2 || '';
      if ($def !~ /(?:DEFAULT NULL|NOT NULL|GENERATED ALWAYS)/) {
        $def= $def." DEFAULT NULL";
      }
      print DUMP2 "$def$last";
    } else {
      print DUMP2 $_;
    }
  }
  close(DUMP1);
  close(DUMP2);

  # When a table is altered e.g. to a new engine and some options are not
  # supported, the unsupported options are wrapped into a comment
  say("normalizeDump removes non-executable comments");
  move($file, $file.'.tmp3');
  open(DUMP1,$file.'.tmp3');
  open(DUMP2,">$file");
  while (<DUMP1>) {
    s/ \/\* .*?\*\///g;
    print DUMP2 $_;
  }
  close(DUMP1);
  close(DUMP2);

  if ($self->versionNumeric() gt '050701') {
    say("normalizeDump removes _binary for version ".$self->versionNumeric);
    move($file, $file.'.tmp4');
    open(DUMP1,$file.'.tmp4');
    open(DUMP2,">$file");
    while (<DUMP1>) {
      # In 5.7 mysqldump writes _binary before corresponding fields
      #   INSERT INTO `t4` VALUES (0x0000000000,'',_binary ''
      if (/INSERT INTO/) {
        s/([\(,])_binary '/$1'/g;
      }
      print DUMP2 $_;
    }
    close(DUMP1);
    close(DUMP2);
  }

  if ($self->versionNumeric() gt '100501') {
    say("normalizeDump removes /* mariadb-5.3 */ comments for version ".$self->versionNumeric);
    move($file, $file.'.tmp5');
    open(DUMP1,$file.'.tmp5');
    open(DUMP2,">$file");
    while (<DUMP1>) {
      # MDEV-19906 started writing /* mariadb-5.3 */ comment
      #   for old temporal data types
      if (s/ \/\* mariadb-5.3 \*\///g) {}
      print DUMP2 $_;
    }
    close(DUMP1);
    close(DUMP2);
  }

  # MDEV-29446 added default COLLATE clause to SHOW CREATE.
  # in 10.3.37, 10.4.27, 10.5.18, 10.6.11, 10.7.7, 10.8.6, 10.9.4, 10.10.2.
  # We can't know whether it was a part of the original definition or not,
  # so we have to remove it unconditionally.
  say("normalizeDump removes COLLATE clause from table and other object definitions");
  move($file, $file.'.tmp6');
  open(DUMP1,$file.'.tmp6');
  open(DUMP2,">$file");
  while (<DUMP1>) {
    if (s/ COLLATE[= ]\w+//g) {}
    print DUMP2 $_;
  }
  close(DUMP1);
  close(DUMP2);

  if ($self->versionNumeric() gt '100600') {
    say("normalizeDump replaces utf8mb3 with utf8 for version ".$self->versionNumeric);
    move($file, $file.'.tmp7');
    open(DUMP1,$file.'.tmp7');
    open(DUMP2,">$file");
    while (<DUMP1>) {
      # Starting from 10.6, utf8 is replaced with utf8mb3. It would be better
      # to make an opposite adjustment (utf8=>utf8mb3 for older versions),
      # but this is easier for now
      if (s/utf8mb3/utf8/g) {}
      print DUMP2 $_;
    }
    close(DUMP1);
    close(DUMP2);
  }

  if (-e $file.'.tmp1') {
    move($file.'.tmp1',$file.'.orig');
#    unlink($file.'.tmp2') if -e $file.'.tmp2';
  } elsif (-e $file.'.tmp2') {
    move($file.'.tmp2',$file.'.orig');
  } elsif (-e $file.'.tmp3') {
    move($file.'.tmp3',$file.'.orig');
  } elsif (-e $file.'.tmp4') {
    move($file.'.tmp4',$file.'.orig');
  } elsif (-e $file.'.tmp5') {
    move($file.'.tmp5',$file.'.orig');
  } elsif (-e $file.'.tmp6') {
    move($file.'.tmp6',$file.'.orig');
  }
}

sub nonSystemDatabases {
  my $self= shift;
  unless ($self->connection) {
    sayError("Could not connect to the server to collect non-system databases");
    return undef;
  }
  return sort @{$self->connection->get_column(
      "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA ".
      "WHERE LOWER(SCHEMA_NAME) NOT IN (".$self->systemSchemaList.")"
    )
  };
}

# XA transactions which haven't been either committed or rolled back
# can further cause locking issues, so different scenarios may want to
# rollback them before doing, for example, DROP TABLE

sub rollbackXA {
  my $self= shift;
  my $xa_transactions= $self->connection->get_column("XA RECOVER", 4);
  if ($xa_transactions) {
    foreach my $xa (@$xa_transactions) {
      say("Rolling back XA transaction $xa");
      $self->connection->execute("XA ROLLBACK '$xa'");
    }
  }
}

sub binary {
    return $_[0]->[MYSQLD_MYSQLD];
}

sub isRunning {
  my $self= shift;
  return $self->serverpid && isPidRunning($self->serverpid);
}

sub stopServer {
    my ($self, $shutdown_timeout) = @_;
    unless ($self->isRunning()) {
      say("Server is not running, nothing to stop");
      return STATUS_OK;
    }
    $shutdown_timeout = $default_shutdown_timeout unless defined $shutdown_timeout;
    my $res= STATUS_OK;

    if ($shutdown_timeout and $self->connection) {
        sayDebug("Stopping server at port ".$self->port);
        ## Use connection routine to ensure reconnect in case connection is
        ## stale (happens i.e. with mdl_stability/valgrind runs)
        sayDebug("Sending SIGTERM");
        $res= $self->kill('TERM',$shutdown_timeout);
        if ($res != STATUS_OK) {
            sayError("Shutdown via SIGTERM failed");
            $res= STATUS_SERVER_SHUTDOWN_FAILURE;
        } else {
          $res= $self->waitForServerToStop($shutdown_timeout)
        }
        if ($res != STATUS_OK) {
            # Terminate process
            sayWarning("Server doesn't shut down properly. Terminating it with SIGABRT");
            $self->backtrace();
            $res= STATUS_SERVER_SHUTDOWN_FAILURE;
            $self->kill('ABRT');
        } else {
            # clean up when server is not alive.
            unlink $self->socketfile if -e $self->socketfile;
            unlink $self->pidfile if -e $self->pidfile;
            $self->[MYSQLD_SERVERPID]= undef;
            say("Server at port ".$self->port." has been stopped");
        }
    } else {
        say("Shutdown timeout or connection is not established, killing the server");
        $res= $self->kill;
    }
    my ($crashes, $errors, $leaks)= $self->checkErrorLogForErrors();
    if ($crashes and scalar(@$crashes)) {
      $res= STATUS_SERVER_CRASHED if $res < STATUS_SERVER_CRASHED;
    } elsif ($leaks and scalar(@$leaks)) {
      $res= STATUS_MEMORY_LEAK if $res < STATUS_MEMORY_LEAK;
    } elsif ($errors and scalar(@$errors)) {
      $res= STATUS_ERRORS_IN_LOG if $res < STATUS_ERRORS_IN_LOG;
    }
    return $res;
}

sub checkDatabaseIntegrity {
  my $self= shift;

  say("Testing database integrity");
  unless ($self->lock_instance() == STATUS_OK) {
    sayError("Failed to lock instance for checkDatabaseIntegrity");
    return STATUS_INTERNAL_ERROR;
  }
  my $conn= $self->connection;
  my $status= STATUS_OK;
  my $foreign_key_check_workaround= 0;
  $self->drop_broken();
  my $databases = $conn->get_column("SHOW DATABASES");
  my $retried_lost_connection= 0;
  ALLDBCHECK:
  foreach my $database (sort @$databases) {
      my $db_status= STATUS_OK;
#      next if $database =~ m{^(information_schema|performance_schema|sys)$}is;
      my $tabl_ref = $conn->query("SELECT TABLE_NAME, TABLE_TYPE, ENGINE FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_SCHEMA='$database'");
      if ($conn->err() && serverGone(errorType($conn->err()))) {
        if ($retried_lost_connection) {
          $status= errorType($conn->err());
          last ALLDBCHECK;
        } else {
          say("Trying again as sometimes the connection gets lost...");
          $retried_lost_connection= 1;
          redo ALLDBCHECK;
        }
      } else {
        $retried_lost_connection= 0;
      }
      # 1178 is ER_CHECK_NOT_IMPLEMENTED
      my %tables=();
      foreach (@$tabl_ref) {
        my @tr= @$_;
        $tables{$tr[0]} = [ $tr[1], $tr[2] ];
      }
      # table => true
      my %repair_done= ();
      # Mysterious loss of connection upon checks, will retry (once)
      CHECKTABLE:
      foreach my $table (sort keys %tables) {
        # Should not do CHECK etc., and especially ALTER, on a view
        next CHECKTABLE if $tables{$table}->[0] eq 'VIEW';
        # S3 tables are ignored due to MDEV-29136
        if ($tables{$table}->[1] eq 'S3') {
          say("Check on S3 table $database.$table is skipped due to MDEV-29136");
          next CHECKTABLE;
        }
        my $check = $conn->get_columns_by_name("CHECK TABLE `$database`.`$table` EXTENDED", 'Msg_type', 'Msg_text');

        if ($conn->err) {
          sayError("Got an error for table ${database}.${table}: ".$conn->print_error);
          # 1178 is ER_CHECK_NOT_IMPLEMENTED. It's not an error
          $db_status= STATUS_DATABASE_CORRUPTION unless ($conn->err() == 1178);
          # Mysterious loss of connection upon checks
          if ($conn->err() == 2013 || $conn->err() == 2002) {
            if ($retried_lost_connection) {
              $status= STATUS_SERVER_UNAVAILABLE;
              last ALLDBCHECK;
            } else {
              say("Trying again as sometimes the connection gets lost...");
              $retried_lost_connection= 1;
              redo CHECKTABLE;
            }
          }
        }
        # CHECK as such doesn't return errors, even on corrupt tables, only prints them
        else {
          my @msg = ($check->[0]->{Msg_type}, $check->[0]->{Msg_text});
          # table_schema.table_name => [table_type, engine, row_format, table_options]
          my %table_attributes= ();
          CHECKOUTPUT:
          for (my $i = 0; $i < $#msg; $i= $i+2)  {
            my ($msg_type, $msg_text)= ($msg[$i], $msg[$i+1]);
            if ($msg_type eq 'status' and $msg_text ne 'OK' or $msg_type =~ /^error$/i) {
              if (not exists $table_attributes{"$database.$table"}) {
                $table_attributes{"$database.$table"}= $conn->get_row("SELECT TABLE_TYPE, ENGINE, ROW_FORMAT, CREATE_OPTIONS FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_SCHEMA='$database' AND TABLE_NAME='$table'");
              }
              my $tname="$database.$table";
              my $engine= $table_attributes{$tname}->[1];
              unless ($engine) {
                  # Something is wrong, table's info was not retrieved from I_S
                  # Try to find out from the file system first (glob because the table can be partitioned)
                  say("Checking ".$self->datadir."/$database for the presence of $table data files");
                  say(join(' ', glob($self->datadir."/$database/$table.*")));
                  if (glob $self->datadir."/$database/$table*.MAD") {
                      # Could happen as a part of
                      # MDEV-20313: Encrypted transactional Aria tables remain corrupt after crash recovery
                      $engine= 'Aria';
                      if (not $repair_done{$table}
                            and defined $self->serverVariable('aria_encrypt_tables')
                            and $self->serverVariable('aria_encrypt_tables') eq 'ON'
                          ) {
                        sayWarning("Aria table `$database`.`$table` was not loaded, : $msg_type : $msg_text");
                        sayWarning("... ignoring due to known bug MDEV-20313, trying to repair");
                        $conn->execute("REPAIR TABLE $tname");
                        $repair_done{$table}= 1;
                        redo CHECKTABLE;
                      }
                  } elsif (glob "$self->datadir/$database/$table*.MYD") {
                      $engine= 'MyISAM';
                  } elsif (glob "$self->datadir/$database/$table*.ibd") {
                      $engine= 'InnoDB';
                  } elsif (glob "$self->datadir/$database/$table*.CSV") {
                      $engine= 'CSV';
                  } else {
                      $engine= 'N/A';
                  }
                  sayError("Table $tname wasn't loaded properly by engine $engine");
                  last CHECKOUTPUT;
              }
              my $attrs= $table_attributes{$tname}->[1]." ".$table_attributes{$tname}->[0]." ROW_FORMAT=".$table_attributes{$tname}->[2];
              if ($table_attributes{$tname}->[1] eq 'Aria') {
                $attrs= ($table_attributes{$tname}->[3] =~ /transactional=1/ ? "transactional $attrs" : "non-transactional $attrs");
              }
              if ($msg_text =~ /is differently defined or of non-MyISAM type or doesn't exist/) {
                sayWarning("For $attrs `$database`.`$table` : $msg_type : $msg_text");
                sayWarning("... ignoring inconsistency for the MERGE table");
                last CHECKOUTPUT;
              }
              elsif ($engine eq 'SPIDER' && $msg_text =~ /An infinite loop is detected when opening table/) {
                sayWarning("For $attrs `$database`.`$table` : $msg_type : $msg_text");
                sayWarning("... ignoring inconsistency for the SPIDER table");
                last CHECKOUTPUT;
              }
              # MDEV-20313: Transactional Aria table stays corrupt after crash-recovery
              elsif ( not $repair_done{$table}
                        and $table_attributes{$tname}->[1] eq 'Aria'
                        and $table_attributes{$tname}->[3] =~ /transactional=1/
                        and $table_attributes{$tname}->[2] eq 'Page'
                        and $msg_text =~ /Found \d+ keys of \d+/ ) {
                sayWarning("For $attrs `$database`.`$table` : $msg_type : $msg_text");
                sayWarning("... ignoring due to known bug MDEV-20313, trying to repair");
                $conn->execute("REPAIR TABLE $tname");
                $repair_done{$table}= 1;
                redo CHECKTABLE;
              }
              # MDEV-20313: Encrypted transactional Aria tables remain corrupt after crash recovery
              elsif ( not $repair_done{$table}
                        and defined $self->serverVariable('aria_encrypt_tables')
                        and $self->serverVariable('aria_encrypt_tables') eq 'ON'
                        and $table_attributes{$tname}->[1] eq 'Aria'
                        and $table_attributes{$tname}->[3] =~ /transactional=1/
                        and $table_attributes{$tname}->[2] eq 'Page'
                        and $msg_text =~ /Checksum for key:  \d+ doesn't match checksum for records|Record at: \d+:\d+  Can\'t find key for index:  \d+|Record-count is not ok; found \d+  Should be: \d+|Key \d+ doesn\'t point at same records as key \d+|Page at \d+ is not delete marked|Key in wrong position at page|Page at \d+ is not marked for index \d+/ ) {
                sayWarning("For $attrs `$database`.`$table` : $msg_type : $msg_text");
                sayWarning("... ignoring due to known bug MDEV-20313, trying to repair");
                $conn->execute("REPAIR TABLE $tname");
                $repair_done{$table}= 1;
                redo CHECKTABLE;
              } elsif (! $foreign_key_check_workaround and $msg_text =~ /Table .* doesn't exist in engine/) {
                sayWarning("For $attrs `$database`.`$table` : $msg_type : $msg_text");
                sayWarning("... possible foreign key check problem. Trying to turn off FOREIGN_KEY_CHECKS and retry");
                $conn->execute("SET FOREIGN_KEY_CHECKS= 0");
                $foreign_key_check_workaround= 1;
                redo CHECKTABLE;
              } elsif (not $repair_done{$table} and ($table_attributes{$tname}->[1] eq 'Aria' and $table_attributes{$tname}->[3] !~ /transactional=1/ or $table_attributes{$tname}->[1] eq 'MyISAM')) {
                sayWarning("For $attrs `$database`.`$table` : $msg_type : $msg_text");
                sayWarning("... non-transactional table may be corrupt after crash recovery, trying to repair");
                $conn->execute("REPAIR TABLE $tname");
                $repair_done{$table}= 1;
                redo CHECKTABLE;
              } else {
                sayError("For $attrs `$database`.`$table` : $msg_type : $msg_text");
                $db_status= STATUS_DATABASE_CORRUPTION;
              }
            } else {
              sayDebug("For table `$database`.`$table` : $msg_type : $msg_text");
            }
          }
        }
      }
      $status= $db_status if $db_status > $status;
      if ($db_status == STATUS_OK) {
        say("Check for database $database OK");
      } else {
        sayError("Check for database $database failed");
      }
  }
  if ($status > STATUS_OK) {
    sayError("Database integrity check failed");
  }
  if ($foreign_key_check_workaround) {
    $conn->execute("SET FOREIGN_KEY_CHECKS= DEFAULT");
  }
  my $xa_ref = $conn->query("XA RECOVER /* checkDatabaseIntegrity */");
  foreach (@$xa_ref) {
    my $xa= $_->[3];
    if ($self->prng->uint16(0,1)) {
      say("Committing recovered XA $xa");
      $conn->query("XA COMMIT '$xa'");
    } else {
      say("Rolling back recovered XA $xa");
      $conn->query("XA ROLLBACK '$xa'");
    }
  }
  $conn->execute("SET FOREIGN_KEY_CHECKS= DEFAULT");
  unless ($self->unlock_instance() == STATUS_OK) {
    sayError("Failed to unlock instance after checkDatabaseIntegrity");
    return STATUS_INTERNAL_ERROR;
  }
  return $status;
}

sub addErrorLogMarker {
  my $self= shift;
  my $marker= shift;

    sayDebug("Adding marker $marker to the error log ".$self->errorlog);
  if (open(ERRLOG,">>".$self->errorlog)) {
    print ERRLOG "$marker\n";
    close (ERRLOG);
  } else {
    sayWarning("Could not add marker $marker to the error log ".$self->errorlog);
  }
}

sub waitForServerToStop {
  my $self= shift;
  my $timeout= shift;
  $timeout = (defined $timeout ? $timeout*2 : MYSQLD_MAX_SERVER_DOWNTIME);
  my $waits= 0;
  while ($self->running && $waits < $timeout) {
    Time::HiRes::sleep(0.5);
    $waits++;
    if ($waits % 60 == 0) {
      say("Still waiting for the server to stop...");
    }
  }
  return ($self->running ? STATUS_SERVER_SHUTDOWN_FAILURE : STATUS_OK);
}

sub getMasterGtidPos {
  my $self= shift;
  my $pos = $self->connection->get_value('SELECT @@gtid_binlog_pos');
  if ($self->connection->err) {
    sayError("Could not retrieve master GTID position: " . $self->connection->print_error);
    return undef;
  }
  unless ($pos) {
    sayWarning("Master GTID position is empty");
  }
  return $pos;
}

sub getMasterPos {
  my $self= shift;
  my ($file, $pos) = @{$self->connection->get_row("SHOW MASTER STATUS")};
  unless ($file && $pos) {
    sayError("Could not retrieve master status");
  }
  return ($file, $pos);
}

sub replicationUsesGtid {
  my $self = shift;
  my $slave_status= $self->getSlaveStatus();
  return ($slave_status && $slave_status->{Using_Gtid} ne 'No');
}

sub syncWithMaster {
  my ($self, $file, $pos, $rpl_timeout)= @_;
  say("Waiting for the slave to synchronize with master (".($file ? "$file, " : '')."$pos)");
  $rpl_timeout ||= 0;
  my $using_gtid = ($pos =~ /^\d+-\d+-\d+/);
  if ($self->connection) {
    $self->connection->execute("SET max_statement_time=0");
    my $wait_result;
    if ($using_gtid) {
      $wait_result = $self->connection->get_value("SELECT MASTER_GTID_WAIT('$pos',$rpl_timeout)");
    } else {
      $wait_result = $self->connection->get_value("SELECT MASTER_POS_WAIT('$file',$pos,$rpl_timeout)");
    }
    if (not defined $wait_result) {
      sayError("Slave failed to synchronize with master");
      my $slave_status= $self->getSlaveStatus();
      foreach my $f ('Last_SQL','Last_IO') {
        if ($slave_status->{$f.'_Errno'}) {
          sayError("${f}_Errno: ".$slave_status->{$f.'_Errno'}." (".$slave_status->{$f.'_Error'}.")");
        }
      }
      return STATUS_REPLICATION_FAILURE;
    } elsif ($wait_result == -1) {
      sayError("Timeout occurred while waiting for the slave to synchronize with the master");
      return STATUS_REPLICATION_TIMEOUT;
    } else {
      say("Slave SQL thread apparently synchronized successfully: $wait_result events executed");
      return STATUS_OK;
    }
  } else {
    sayError("Lost connection to the slave");
    return STATUS_REPLICATION_FAILURE;
  }
}

sub getSlaveStatus {
  my $self= shift;
  my $status= undef;
  # Cannot do selectrow_array, as fields have different positions in different versions
  if ($self->connection) {
    $status= $self->connection->get_columns_by_name("SHOW SLAVE STATUS /* getSlaveStatus */");
  }
  return $status->[0];
}

sub waitForServerToStart {
  my $self= shift;
  my $waits= 0;
  while (!$self->running && $waits < MYSQLD_MAX_SERVER_DOWNTIME) {
    Time::HiRes::sleep(0.5);
    $waits++;
  }
  return $self->running;
}

# wait_time is how long clients should be waiting for the server to come back.
# Negative value means no wait
# restart_type is "clean" or a signal name ("kill","abrt","segv");
sub startPlannedDowntime {
  my ($self, $restart_type, $wait_time)= @_;
  $restart_type= ($restart_type ? uc($restart_type) : 'CLEAN');
  $wait_time= 0 unless defined $wait_time;
  my $status;
  if ($restart_type !~ /^(?:CLEAN|KILL|ABRT|SEGV)$/) {
    sayError("Wrong value for restart_type ($restart_type), assuming clean");
    $restart_type= 'CLEAN';
  }
  say("Starting planned downtime, waiting $wait_time seconds, type $restart_type");
  set_expectation($self->vardir,"$wait_time\n(seconds to wait)");
  if ($restart_type eq 'CLEAN') {
    my $shutdown_timeout= ($wait_time >= 0 ? int($wait_time/2) : $default_shutdown_timeout);
    $status= $self->stopServer($shutdown_timeout);
  } else {
    $status= $self->kill($restart_type);
  }
  return $status;
}

sub setFinalDowntime {
  my $self= shift;
  sayDebug("Writing a message about final downtime");
  set_expectation($self->vardir,"-1\n(seconds to wait)");
}

sub endPlannedDowntime {
  my $self= shift;
  sayDebug("Unsetting planned downtime");
  unset_expectation($self->vardir);
}

sub waitPlannedDowntime {
  my $self= shift;
  my $downtime= 0;
  my $expect_file= $self->vardir.'/expect';
  my $last_mod_time;
 EXPECTATION:
  if (-e $expect_file) {
    $last_mod_time = -M $expect_file;
    if (open(DOWNTIME,$expect_file)) {
      $downtime= <DOWNTIME>;
      chomp $downtime;
      close(DOWNTIME);
      sayDebug("Found expect file, downtime $downtime");
    } else {
      sayError("Could not check for the expect flag: $!");
    }
  }
  if ($downtime > 0) {
    sayDebug("Server: planned downtime, waiting up to $downtime seconds");
    $self->[MYSQLD_SERVERPID]= undef;
    while ($downtime--) {
      unless (-e $expect_file) {
        sayDebug("Expect file disappeared");
        last;
      }
      unless ($last_mod_time == (-M $expect_file)) {
        sayDebug("Expect file was updated, re-reading it");
        goto EXPECTATION;
      }
      sleep 1;
    }
    if ($self->running) {
      sayDebug("Server is running again");
      return STATUS_OK;
    } else {
      sayError("Server is not running");
      return STATUS_SERVER_UNAVAILABLE;
    }
  } elsif ($downtime < 0) {
    sayDebug("Server: planned downtime, no need to wait");
    return STATUS_SERVER_STOPPED;
  } else {
    sayWarning("Server: the downtime isn't planned");
    return STATUS_CRITICAL_FAILURE;
  }
}

sub isPlannedDowntime {
  my $self= shift;
  return (-e $self->vardir.'/expect');
}

sub backupDatadir {
  my $self= shift;
  my $backup_name= shift;

  say("Copying datadir... (interrupting the copy operation may cause investigation problems later)");
  copy_dir($self->datadir, $backup_name);
}

# Extract important messages from the error log.
# The check starts from the last seen marker or from the beginning of the log.
# It is meant to be called upon each server shutdown
sub checkErrorLogForErrors {
  my $self= shift;

  my @crashes= ();
  my @errors= ();
  my @leaks= ();

  open(ERRLOG, $self->errorlog);
  my $found_marker= 0;
  my $marker= $self->[MYSQLD_LAST_CHECKED_MARKER];
  my $last_marker= undef;
  my $server_is_being_killed= 0;

  say("Checking log ".$self->errorlog." for important errors starting from " . ($marker ? "marker $marker" : 'the beginning'));

  my $count= 0;
  my $is_wsrep= 0;
  my %missing_plugins= ();
  my %immature_plugins= ();
  while (<ERRLOG>)
  {
    if (/^SHUTDOWN_\d+$|^KILL_\d+_\w*$/) {
      $last_marker= $_;
      chomp $last_marker;
      if ($last_marker =~ /^KILL/) {
        $server_is_being_killed= 1;
      }
    } elsif (/Starting.*as process.*/) {
      # The server is restarted, the last KILL marker isn't important anymore
      $server_is_being_killed= 0;
      # Maybe it's not a Galera after restart
      $is_wsrep= 0;
    } elsif (/WSREP: Loading provider/) {
      $is_wsrep= 1;
    }

    # If a marker is defined, we skip all lines until we find it
    next if $marker and (not $found_marker) and not ($_ =~ /^$marker$/);

    # Either we found the last checked marker, or it wasn't defined,
    # all the same, we are checking from here
    $found_marker= 1;
    $_ =~ s{[\r\n]}{}isg;

    # Ignore certain errors
    next if $self->isRecordIgnored($_);
    # WSREP probably ignores these errors anyway
    next if $is_wsrep && /Slave SQL: Error/;

    # MDEV-20320
    if ($_ =~ /Failed to find tablespace for table .* in the cache\. Attempting to load the tablespace with space id/) {
        say("Encountered symptoms of MDEV-20320, variant 1");
        next;
    }
    # MDEV-20320 2nd part
    if ($_ =~ /InnoDB: Refusing to load .* \(id=\d+, flags=0x\d+\); dictionary contains id=\d+, flags=0x\d+/) {
        $_=<ERRLOG>;
        if (/InnoDB: Operating system error number 2 in a file operation/) {
            $_=<ERRLOG>;
            if (/InnoDB: The error means the system cannot find the path specified/) {
                $_=<ERRLOG>;
                if (/InnoDB: If you are installing InnoDB, remember that you must create directories yourself, InnoDB does not create them/) {
                    $_=<ERRLOG>;
                    if (/InnoDB: Could not find a valid tablespace file for .*/) {
                        say("Encountered symptoms of MDEV-20320, variant 2");
                        next;
                    }
                }
            }
        }
    }
    # Ignore "Couldn't load plugins", but only if it's the case of a missing library
    # or incompatible maturity level
    # (.dll and "The specified module could not be found" are for Windows)
    if (/Can't open shared library '.*[\/\\](.*?\.(?:so|dll))' \(errno: .*, (?:cannot open shared object file: No such file or directory|The specified module could not be found)/s) {
      $missing_plugins{$1}= 1;
      next;
    }
    elsif (/Can't open shared library '(.*?\.(?:so|dll))' \(errno: .*, Loading of .* plugin .* is prohibited by --plugin-maturity=.*\)/s) {
      $immature_plugins{$1}= 1;
      next;
    }
    elsif (/Couldn't load plugins from '(.*?)'/ and defined $missing_plugins{$1}) {
      sayWarning("Ignore missing plugin $1");
      next;
    }
    elsif (/Couldn't load plugins from '(.*?)'/ and defined $immature_plugins{$1}) {
      sayWarning("Ignore plugin with insufficient maturity $1");
      next;
    }

    # Crashes
    if (
           $_ =~ /Assertion\W/is
        or ( $_ =~ /got\s+signal/is and not $server_is_being_killed )
        or ( $_ =~ /segmentation fault/is and not $server_is_being_killed )
        or ( $_ =~ /segfault/is and not $server_is_being_killed )
        or ( $_ =~ /got\s+exception/is and not $server_is_being_killed )
        or $_ =~ /safe_mutex: Found wrong usage of mutex/is
        or $_ =~ /ERROR: AddressSanitizer|ERROR: MemorySanitizer/is
    ) {
      push @crashes, $_;
    }
    elsif (
           $_ =~ /ERROR: LeakSanitizer/is
        or /Memory not freed/is
    ) {
      push @leaks, $_;
    }
    # Other errors
    elsif (
           $_ =~ /\[ERROR\]\s+\S/s
        or $_ =~ /InnoDB:\s+Error:/s
        or $_ =~ /registration as a STORAGE ENGINE failed/s
    ) {
      push @errors, $_;
    }
  }
  close(ERRLOG);
  $self->[MYSQLD_LAST_CHECKED_MARKER]= $last_marker;
  if (scalar @crashes) {
    sayError("------- Crash-like lines in the error log --------------");
    sayError(join "\n", @crashes);
    sayError("------- End of crash-like lines in the error log -------");
  }
  if (scalar @leaks) {
    sayError("------- Memory leak-like lines in the error log --------------");
    sayError(join "\n", @leaks);
    sayError("------- End of memory leak-like lines in the error log -------");
  }
  if (scalar @errors) {
    sayError("------- Error messages in the error log --------------");
    sayError(join "\n", @errors);
    sayError("------- End of error messages in the error log -------");
  }

  return (\@crashes, \@errors, \@leaks);
}

# Helper for errorLogReport and checkErrorLogForErrors to ignore
# certain errors and other error log messages
sub isRecordIgnored {
  my ($self,$line)= @_;
  return 0 if ($line =~ 'Fatal error');
  my $res= (
        (($line =~ /\[Note\]|\[Warning\]/) && ($line !~ /The slave is applying a ROW event on behalf of/))
    or  $line =~ /^\s*$/s
    or  $line =~ /Can't open and lock privilege tables/s
    or  $line =~ /Couldn't fix table with quick recovery: Found wrong number of deleted records/s
    or  $line =~ /Error reading packet from server: Lost connection to server during query/s
    or  $line =~ /Event Scheduler: /s
    or  $line =~ /ib_buffer_pool' for reading: No such file or directory/s
    or  $line =~ /Incorrect definition of table (?:mysql\.event|mysql\.column_stats)/s
    or  $line =~ /innodb_table_stats/s
    or  $line =~ /InnoDB: .*because after adding it, the row size is/s
    or  $line =~ /InnoDB: \(1\) Table rename would cause two/s
    or  $line =~ /InnoDB: \(2\) Table/s
    or  $line =~ /InnoDB: Cannot delete\/update rows with cascading foreign key constraints that exceed max depth of/s
    or  $line =~ /InnoDB: Cannot save (?:table|index) statistics for table.*Lock wait timeout/s
    or  $line =~ /InnoDB: Deleting persistent statistics for table/s
    or  $line =~ /InnoDB: DROP TABLE .*: Deadlock/s
    or  $line =~ /InnoDB: Failed to load table .* which has a foreign key constraint with.*/s
    or  $line =~ /InnoDB: FTS_DOC_ID must be larger than/s
    or  $line =~ /InnoDB: If table .* it can be that there are still queries running on the table/s
    or  $line =~ /InnoDB: In .* is referenced in foreign key constraints which are not compatible with the new table definition/s
    or  $line =~ /InnoDB: Invalid column (?:name|type) for stopword table/s
    or  $line =~ /InnoDB: Possible reasons/s
    or  $line =~ /InnoDB: Table rename might cause two FOREIGN KEY constraints to have the same internal name in case-insensitive comparison/s
    or  $line =~ /InnoDB: Transaction was aborted due to Deadlock/s
    or  $line =~ /InnoDB: Unable to rename statistics from/s
    or  $line =~ /InnoDB: User stopword table .* does not exist/s
    or  $line =~ /Invalid roles_mapping table entry user/s
    or  $line =~ /Missing system table mysql\.roles_mapping; please run mysql_upgrade to create it/s
    or  $line =~ /MYSQL_BIN_LOG::purge_logs was called with file .* not listed in the index/s
    # MDEV-37339 doesn't appear to be properly backported
    or  $line =~ /(?:mysqld|mariadbd): caching_sha2_password: failed to read private_key\.pem/
    or  $line =~ /(?:mysqld|mariadbd): Deadlock found when trying to get lock/s
    or  $line =~ /(?:mysqld|mariadbd): Got error '144 "Table is crashed and last repair failed"' for .*/s
    or  $line =~ /(?:mysqld|mariadbd): Got error '145 "Table was marked as crashed and should be repaired"'/s
    or  $line =~ /(?:mysqld|mariadbd): Incorrect information in file/s
    or  $line =~ /(?:mysqld|mariadbd): Lock wait timeout exceeded; try restarting transaction/s
    or  $line =~ /(?:mysqld|mariadbd): (?:Out of sort memory, consider increasing server sort buffer size|Недостаточно памяти для сортировки)/s
    # Snapshot isolation
    or  $line =~ /(?:mysqld|mariadbd): Record has changed since last read in table/s
    or  $line =~ /(?:mysqld|mariadbd): Table .* is marked as crashed and last \(automatic\?\) repair failed/s
    or  $line =~ /(?:mysqld|mariadbd): Table .* is marked as crashed and should be repaired/s
    or  $line =~ /(?:mysqld|mariadbd): (?:The table .* is full|Таблица .* переполнена|表.*已满)/s
    or  $line =~ /(?:mysqld|mariadbd): This transaction was rolled back and cannot be committed\. Only supported operation is to roll it back, so all pending changes will be discarded\. Please restart another transaction/
    or  $line =~ /Run recovery again without --q/s
    or  $line =~ /server_audit: Query log limit was changed/s
    or  $line =~ /server_audit: SysLog facility was changed/s
    or  $line =~ /RocksDB: Failed .*Status: Invalid argument: Transaction name must be unique/s
    or  $line =~ /Slave I\/O: error reconnecting to master/s
    or  $line =~ /Write to binary log failed: Multi-row statements required more than 'max_binlog_stmt_cache_size' bytes of storage/s
    # CSV is not crash-safe x 2
    or  $line =~ /(?:mysqld|mariadbd): Table 'general_log' is marked as crashed and should be repaired/s
    or  $line =~ /(?:mysqld|mariadbd): Table 'slow_log' is marked as crashed and should be repaired/s
    # MDEV-32201 (join_init_read_record() wrongly issues HA_ERR_OUT_OF_MEM)
    or  $line =~ /Got error 128 when reading table/s
    # MDEV-22927 and many more
    or  $line =~ /(?:mysqld|mariadbd): Can't find record in/s
    # MDEV-32772 (Unexpected "aria_sort_buffer_size is too small" error)
    or  $line =~ /aria_sort_buffer_size is too small\. Current aria_sort_buffer_size:/s
    # MDEV-32774 (HANDLER after DISABLE KEYS)
    or  $line =~ /mysql_ha_read: Got error 124 when reading table/s
    # MDEV-35487 (innodb_snapshot_isolation=ON)
    or  $line =~ /Got error 123 when reading table/s
    # MDEV-40583
    or  $line =~ /Failed to parse histogram for table .*: Un-escape error at offset/s
    # MDEV-40535
    or  $line =~ /Got error 1054 when reading table .*spider.*/s
  );
  return $res;
}

# Full error log report.
# It is more verbose than checkErrorLogForErrors (extracts more lines),
# and is meant to be called at the end of a test only.
# The check is performed from the beginning of the log, but KILL markers
# are taken into account to avoid noise created by intentional crashes
sub errorLogReport {
  my $self= shift;
  my $vardir= $self->vardir;

  my @logs= glob("$vardir/mysql.err*");

  foreach my $log (@logs) {
    next unless ((-e $log) && (-s $log > 0));
    unless (open(ERRLOG, $log)) {
      sayError("Could not open error log $log: $!");
      next;
    }
    my @lines= ();
    my $server_is_being_killed= 0;

    while (<ERRLOG>) {
      if (/Starting.*as process.*|Shutdown complete/s) {
        $server_is_being_killed= 0;
        push @lines, $_;
      };
      next if $server_is_being_killed;
      if (/^KILL_\d+_\w*$/s) {
        $server_is_being_killed= 1;
      }
      next if $self->isRecordIgnored($_);
      push @lines, $_;
    }
    close(ERRLOG);
    if (scalar(@lines)) {
      say("----------- HIGHLIGHTS FROM $log ------------------------------\n");
      print(@lines);
      say("----------- END OF HIGHLIGHTS FROM $log -----------------------\n");
    }
  }
}

sub serverVariables {
    my $self = shift;
    if (not keys %{$self->[MYSQLD_SERVER_VARIABLES]}) {
        my $array_ref = $self->connection->query("SHOW VARIABLES");
        my %vars = ();
        foreach my $r (@$array_ref) {
            # On Windows, absolute paths (basedir, datadir, log_bin_basename
            # etc.) are converted to forward slashes, as all paths in RQG
            $r->[1]= win2unixPath($r->[1]) if osWindows() and defined $r->[1] and $r->[1] =~ /^[A-Za-z]:[\\\/]/;
            $vars{$r->[0]} = $r->[1];
        }
        $self->[MYSQLD_SERVER_VARIABLES] = \%vars;
    }
    return $self->[MYSQLD_SERVER_VARIABLES];
}

sub serverVariable {
    my ($self, $var) = @_;
    return $self->serverVariables()->{$var};
}

sub running {
    my($self) = @_;
    my $pid= $self->serverpid;
    unless ($pid and $pid =~ /^\d+$/) {
      if (-f $self->pidfile) {
        $pid= get_pid_from_file($self->pidfile);
      }
    }
    if ($pid and $pid =~ /^\d+$/) {
      if (osWindows()) {
        return isPidRunning($pid)
      } else {
        # It looks like in some cases the process may be not responding
        # to ping but is still not quite dead
        return (-e "/proc/$pid")
      }
    } else {
      sayDebug("PID not found");
      return 0;
    }
}

# Searches for a file (normally a binary) in subdirectories of base directories.
# On Windows, .exe is appended to the names which don't have an extension,
# and for each subdirectory, Visual Studio build configuration
# subdirectories (Debug, RelWithDebInfo, Release) are also searched
sub _find {
    my($self, $bases, $subdir, @names) = @_;

    if (osWindows()) {
      @names= map { /\.[^\/]+$/ ? $_ : exe_name($_) } @names;
      $subdir= [ map { ("$_/Debug", "$_/RelWithDebInfo", "$_/Release", $_) } @$subdir ];
    }
    foreach my $base (@$bases) {
        foreach my $s (@$subdir) {
          foreach my $n (@names) {
                my $path  = $base."/".$s."/".$n;
                return $path if -f $path;
          }
        }
    }
    # If we are here, we haven't found what we were looking for
    my $paths = "";
    foreach my $base (@$bases) {
        $paths .= join(",",map {"'".$base."/".$_."'"} @$subdir).",";
    }
    my $names = join(" or ", @names );
    sayWarning("Cannot find '$names' in $paths");
    return undef;
}

sub host {
  return $_[0]->[MYSQLD_HOST];
}

sub dsn {
    my ($self,$user) = @_;
    $user= $self->[MYSQLD_USER] unless $user;
    return dbi_dsn(host => $self->[MYSQLD_HOST],
                   port => $self->[MYSQLD_PORT],
                   user => $user,
                   server_prepare => ($self->[MYSQLD_PS_PROTOCOL] ? 1 : undef),
                   @_[2..$#_]);
}

sub connect {
  my ($self, $name, $role)= @_;
  $name= 'SRV' unless defined $name;
  $role= 'super' unless defined $role;
  my ($conn, $err)= Connection::Perl->new( server => $self, role => $role, name => $name );
  unless ($conn) {
    sayError("Connection $name failed with error $err")
  }
  return $conn;
}

sub connection {
  unless (defined $_[0]->[MYSQLD_SERVER_CONNECTION] && $_[0]->[MYSQLD_SERVER_CONNECTION]->alive) {
    $_[0]->[MYSQLD_SERVER_CONNECTION]= $_[0]->connect();
  }
  return $_[0]->[MYSQLD_SERVER_CONNECTION];
}

sub _findDir {
    my($self, $bases, $subdir, $name) = @_;

    foreach my $base (@$bases) {
        foreach my $s (@$subdir) {
            my $path  = $base."/".$s."/".$name;
            return $base."/".$s if -f $path;
        }
    }
    my $paths = "";
    foreach my $base (@$bases) {
        $paths .= join(",",map {"'".$base."/".$_."'"} @$subdir).",";
    }
    croak "Cannot find '$name' in $paths";
}

sub _absPath {
    my ($self, $path) = @_;

    if (osWindows()) {
        return
            $path =~ m/^[A-Z]:[\/\\]/i;
    } else {
        return $path =~ m/^\//;
    }
}

sub version {
    my($self) = @_;

    if (not defined $self->[MYSQLD_VERSION]) {
        my $ver;
        if (osWindows()) {
          # mysql_config is a shell script, it is not available on Windows.
          # Server output: "<path> Ver 10.6.28-MariaDB..." or "Ver 10.6.28-23-MariaDB-enterprise..."
          my $out= `"$self->[MYSQLD_MYSQLD]" --version 2>&1`;
          ($ver)= ($out =~ /Ver\s+(\d+\.\d+\.\d+(?:-\d+)?)/);
          sayError("Could not determine server version from '$out'") unless defined $ver;
        } else {
          my $conf = $self->_find([$self->basedir],
                                  ['scripts',
                                   'bin',
                                   'sbin'],
                                  'mysql_config.pl', 'mysql_config');
          ## This will not work if there is no perl installation,
          ## but without perl, RQG won't work either :-)
          $ver = `perl $conf --version`;
          chop($ver);
        }
        $self->[MYSQLD_VERSION] = $ver;
        if ($ver =~ /^\d+\.\d+\.\d+\-\d+$/) {
          $self->[MYSQLD_ES]= 1;
        } else {
          $self->[MYSQLD_ES]= 0;
        }
    }
    return $self->[MYSQLD_VERSION];
}

sub enterprise {
  my $self= shift;
  unless (defined $self->[MYSQLD_ES]) {
    $self->version;
  }
  return $self->[MYSQLD_ES];
}

sub majorVersion {
    my($self) = @_;

    if (not defined $self->[MYSQLD_MAJOR_VERSION]) {
        my $ver= $self->version;
        if ($ver =~ /(\d+\.\d+)/) {
            $self->[MYSQLD_MAJOR_VERSION]= $1;
        }
    }
    return $self->[MYSQLD_MAJOR_VERSION];
}

sub printInfo {
    my($self) = @_;

    say("Server version: ". $self->version);
    say("Binary: ". $self->binary);
    say("Build type: ". $self->[MYSQLD_SERVER_TYPE]);
    say("Datadir: ". $self->datadir);
    say("Tmpdir: ". $self->tmpdir);
}

sub versionNumbers {
    my($self) = @_;

    $self->version =~ m/([0-9]+)\.([0-9]+)\.([0-9]+)/;

    return (int($1),int($2),int($3));
}

sub versionNumeric {
    return versionN6($_[0]->version);
}

#############  Version specific stuff

sub _messages {
    my ($self) = @_;

    if ($self->_olderThan(5,5,0)) {
        return "--language=".$self->[MYSQLD_MESSAGES]."/english";
    } else {
        return "--lc-messages-dir=".$self->[MYSQLD_MESSAGES];
    }
}

sub _logOptions {
    my ($self) = @_;

    if ($self->_olderThan(5,1,29)) {
        return ["--log=".$self->logfile];
    } else {
        if ($self->[MYSQLD_GENERAL_LOG]) {
            return ["--general-log", "--general-log-file=".$self->logfile];
        } else {
            return ["--general-log-file=".$self->logfile];
        }
    }
}

# For _olderThan and _notOlderThan we will match according to InnoDB versions
# 10.0 to 5.6
# 10.1 to 5.6
# 10.2 to 5.6
# 10.2 to 5.7

sub _olderThan {
    my ($self,$b1,$b2,$b3) = @_;

    my ($v1, $v2, $v3) = $self->versionNumbers;

    if    ($v1 == 10 and $b1 == 5 and $v2 >= 0 and $v2 < 3) { $v1 = 5; $v2 = 6 }
    elsif ($v1 == 10 and $b1 == 5 and $v2 >= 3) { $v1 = 5; $v2 = 7 }
    elsif ($v1 == 5 and $b1 == 10 and $b2 >= 0 and $b2 < 3) { $b1 = 5; $b2 = 6 }
    elsif ($v1 == 5 and $b1 == 10 and $b2 >= 3) { $b1 = 5; $b2 = 7 }

    my $b = $b1*1000 + $b2 * 100 + $b3;
    my $v = $v1*1000 + $v2 * 100 + $v3;

    return $v < $b;
}

sub _isMySQL {
    my $self = shift;
    my ($v1, $v2, $v3) = $self->versionNumbers;
    return ($v1 == 8 or $v1 == 5 and ($v2 == 6 or $v2 == 7));
}

sub _notOlderThan {
    return not _olderThan(@_);
}

# Starts a process on Windows without a shell, returns its pid or undef.
# The command line must start with the quoted path to the executable
# (as generateCommand creates it).
# The process inherits our STDOUT/STDERR (like 2>&1 to the RQG output on Linux).
# It is created in a new process group, so that Ctrl+C in the console
# doesn't shut it down (on Linux the server ignores SIGINT); leftover
# processes are killed by group_cleaner instead
sub _spawnWindowsProcess {
  my $command= shift;
  my ($app)= ($command =~ /^"([^"]+)"/);
  unless ($app) {
    sayError("Cannot start '$command': the command line doesn't start with a quoted executable path");
    return undef;
  }
  my $proc;
  unless (Win32::Process::Create($proc, $app, $command, 1,
            Win32::Process::NORMAL_PRIORITY_CLASS() | Win32::Process::CREATE_NEW_PROCESS_GROUP(),
            '.'))
  {
    sayError("Could not start $app: ".Win32::FormatMessage(Win32::GetLastError()));
    return undef;
  }
  return $proc->GetProcessID();
}

# Windows replacement for SIGTERM: requests a normal shutdown via SQL.
# A dedicated short-lived connection with timeouts is used, so that
# a hanging server does not block the caller (who waits for the process
# to disappear and escalates if it doesn't)
sub _shutdownViaSQL {
  my $self= shift;
  my $dbh= DBI->connect($self->dsn('root', connect_timeout => 10, read_timeout => 30), undef, undef,
                        { PrintError => 0, RaiseError => 0, AutoCommit => 1 });
  my $conn = $self->connection() || $self->connect();
  unless ($conn) {
	sayWarning("Could not connect to the server to shut it down");
	return;
  }
  $conn->execute("SHUTDOWN");
  # The connection is normally lost upon shutdown, errors are expected
}

# Windows replacement for the gdb-based backtrace. Requires cdb.exe
# (Debugging Tools for Windows) in PATH. The debugger is attached
# non-invasively, the server keeps running
sub _backtraceWindows {
  my $self= shift;
  my $cdb= find_in_path('cdb');
  unless ($cdb) {
    sayWarning("cdb (Debugging Tools for Windows) was not found in PATH, cannot get stack traces from the server ".$self->id);
    return undef;
  }
  my $bt_file= $self->vardir.'/../threads_pid_'.$self->id.'_'.$self->serverpid.'_'.(strftime("%Y%m%d%H%M%S", localtime)).'.txt';
  my $bindir= unix2winPath(dirname($self->binary));
  my $cmd= "\"$cdb\" -pv -p ".$self->serverpid." -y \"$bindir\" -lines -c \"!sym prompts off; ~*kc; qd\" > \"$bt_file\" 2>&1";
  say("Running $cmd");
  if (system($cmd) == 0) {
    say("Stack trace from the server ".$self->id.", pid ".$self->serverpid." stored as $bt_file");
    return $bt_file;
  } else {
    sayError("Failed to store stack trace from the server ".$self->id.", process ".$self->serverpid);
    return undef;
  }
}

# Returns the number of server startups recorded in the error log,

# and the pid of the last one
sub _server_starts_in_errorlog {
  my $errorlog= shift;
  my ($count, $pid)= (0, undef);
  if (open(my $fh, '<', $errorlog)) {
    while (<$fh>) {
      if (/Starting MariaDB .* as process [0-9][0-9]*|starting as process [0-9][0-9]*/) {
        $count++;
        ($pid)= /.*as process ([0-9]*)/;
      }
    }
    close($fh);
  }
  return ($count, $pid);
}

sub get_pid_from_file {

  my $fname= shift;
  my $separ= $/;
  $/= undef;
  open(PID,$fname) || croak("Could not open pid file $fname for reading");
  my $p = <PID>;
  close(PID);
  $p =~ s/.*?([0-9]+).*/$1/;
  $/= $separ;
  chomp $p;
  return $p;
}

sub storeMetaData {
# metadata_type:
# - static (collations, timezones)
# - system (system schemata)
# - nonsystem (non-system schemata)
# - schemata (all schemata except for exempt)
# - all (all schemata except for exempt, + collations/timezones, + whatever else we later start dumping)
# wait_for_threads (optional) means that before dumping the files,
# we will be waiting for the given number of executor_NNN_ready flags
# (indicating that the executors have done everything they wanted before
#  the data reload)
#  
# Created files:
# collations.<timestamp>
# timezones.<timestamp>
# system-tables.<timestamp>
# system-proc.<timestamp>
# nonsystem-tables.<timestamp>
# nonsystem-proc.<timestamp>

  my ($self, $metadata_type, $maxtime, $wait_for_threads)= @_;

  $wait_for_threads= 0 unless defined $wait_for_threads;
  my $vardir= $self->vardir;
  my $dumpdir= $vardir."/metadata";
  mkpath($dumpdir);
  
  my @waiters= ();
  my $status= DBSTATUS_OK;

  #unless ($maxtime) {
  #  sayError("Max time for metadata dump must be defined, cannot wait forever");
  #  $status= DBSTATUS_FAILURE;
  #  goto METAERR;
  #}
  $maxtime= 3600;

  unless (defined $self->[MYSQLD_METADATA_CONNECTION] && $self->[MYSQLD_METADATA_CONNECTION]->alive) {
    $self->[MYSQLD_METADATA_CONNECTION]= $self->connect('MET');
  }
  my $end_time= time()+$maxtime;

  while ($self->[MYSQLD_METADATA_CONNECTION] && $self->[MYSQLD_METADATA_CONNECTION]->alive && time() < $end_time && scalar(@waiters) < $wait_for_threads) {
    sayDebug("Waiting for $wait_for_threads executors to get ready for new metadata dump, so far found ".scalar(@waiters).", ".($end_time-time())." sec left");
    sleep 1;
    @waiters= glob("$vardir/executor_*_ready");
  };

  if (time() >= $end_time) {
    sayError("Not enough time to do the metadata dump");
    $status= DBSTATUS_FAILURE;
    goto METAERR;
  }

  my $conn= $self->[MYSQLD_METADATA_CONNECTION];
  unless ($conn && $conn->alive) {
    if ($self->isPlannedDowntime()) {
      sayDebug("Metadata dumper could not establish connection due to planned downtime");
      $status= STATUS_SERVER_STOPPED;
    } else {
      sayError("Metadata dumper could not establish connection");
      $status= STATUS_SERVER_UNAVAILABLE;
    }
    goto METAERR;
  }

  if (defined $self->serverVariable('max_tmp_total_space_usage')) {
    $conn->execute('SET @@global.max_tmp_total_space_usage=0, @@max_tmp_session_space_usage=0');
  }

  my @files= ();

  my $timeout= $end_time - time();
  sayDebug("Starting dumping $metadata_type metadata with $timeout sec timeout".($wait_for_threads ? ", for $wait_for_threads waiters" : ""));

  # The function re-run the query if it returned "file already exists",
  # because it could be that the query started executing, created the file,
  # got interrupted by server restart, and was retried unsuccessfully
  # within the connection logic
  sub store_to_outfile {
    my ($f, $q1, $q2, $errmsg)= @_;
    # If executors are waiting, we should produce the result regardless the timeout
    my $statement_time= "/*!100102 SET STATEMENT max_statement_time=$timeout FOR */";

    if ($conn) {
      my $query= $statement_time." ".$q1." INTO OUTFILE '$f' FIELDS TERMINATED BY ';' ".$q2;
      unlink $f;
      $conn->execute($query);
      if ($conn->err == 1086) {
        sayWarning("File $f already existed, removing and retrying");
        unlink $f;
        $conn->execute($query);
      }
    }
    if (not defined $conn or $conn->err) {
      sayError($errmsg . ($conn ? ": ".$conn->print_error : ""));
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
  }

  if ($metadata_type eq 'all' or $metadata_type eq 'static') {
    push @files, "$dumpdir/collations";
    store_to_outfile( $files[$#files],
      "SELECT collation_name,character_set_name ",
      "FROM information_schema.collations",
      "Collations dump failed"
    );
    push @files, "$dumpdir/timezones";
    store_to_outfile( $files[$#files],
      "SELECT Name ",
      "FROM mysql.time_zone_name",
      "Timezone dump failed"
    );
  }

  if ($metadata_type ne 'static')
  {
    my $tbl_query_p1= "SELECT table_schema, table_name, table_type";
    my $tbl_query_p2= "FROM information_schema.tables";
    my $col_query_p1= "SELECT table_schema, table_name, column_name, column_key, data_type, character_maximum_length";
    my $col_query_p2= "FROM information_schema.columns";
    my $ind_query_p1= "SELECT table_schema, table_name, column_name, index_name, non_unique XOR 1";
    my $ind_query_p2= "FROM information_schema.statistics";
    my $proc_query_p1= "SELECT db, name, type";
    my $proc_query_p2= "FROM mysql.proc";
    my $db_query_p1= "SELECT schema_name";
    my $db_query_p2= "FROM information_schema.schemata";

    my $system_schemata= $self->systemSchemaList();
    my $exempt_schemata= "'transforms'";

    if ($conn) {
      if ($metadata_type ne 'nonsystem')
      {
        # System db
        push @files, "$dumpdir/system-db";
        store_to_outfile( $files[$#files],
          $db_query_p1,
          $db_query_p2." WHERE schema_name IN ($system_schemata)",
          "System schemata dump failed"
        );
        # System tables
        push @files, "$dumpdir/system-tables";
        store_to_outfile( $files[$#files],
          $tbl_query_p1,
          $tbl_query_p2." WHERE table_schema IN ($system_schemata)",
          "System table dump failed"
        );
        # System table columns
        push @files, "$dumpdir/system-columns";
        store_to_outfile( $files[$#files],
          $col_query_p1,
          $col_query_p2." WHERE table_schema IN ($system_schemata)",
          "System table column dump failed"
        );
        # System table columns
        push @files, "$dumpdir/system-indexes";
        store_to_outfile( $files[$#files],
          $ind_query_p1,
          $ind_query_p2." WHERE table_schema IN ($system_schemata)",
          "System table index dump failed"
        );
        # System stored proc
        push @files, "$dumpdir/system-proc";
        store_to_outfile( $files[$#files],
          $proc_query_p1,
          $proc_query_p2." WHERE db IN ($system_schemata)",
          "System proc dump failed"
        );
      }
      if ($metadata_type ne 'system')
      {
        # Non-system db
        push @files, "$dumpdir/nonsystem-db";
        store_to_outfile( $files[$#files],
          $db_query_p1,
          $db_query_p2." WHERE schema_name NOT IN ($system_schemata,$exempt_schemata)",
          "Non-system schemata dump failed"
        );
        # Non-system tables
        push @files, "$dumpdir/nonsystem-tables";
        store_to_outfile( $files[$#files],
          $tbl_query_p1,
          $tbl_query_p2." WHERE table_schema NOT IN ($system_schemata,$exempt_schemata)",
          "Non-system table dump failed"
        );
        # Non-system table columns
        push @files, "$dumpdir/nonsystem-columns";
        store_to_outfile( $files[$#files],
          $col_query_p1,
          $col_query_p2." WHERE table_schema NOT IN ($system_schemata,$exempt_schemata)",
          "Non-system table column dump failed"
        );
        # Non-system table indexes
        push @files, "$dumpdir/nonsystem-indexes";
        store_to_outfile( $files[$#files],
          $ind_query_p1,
          $ind_query_p2." WHERE table_schema NOT IN ($system_schemata,$exempt_schemata)",
          "Non-system table index dump failed"
        );
        # Non-system stored procedures
        push @files, "$dumpdir/nonsystem-proc";
        store_to_outfile( $files[$#files],
          $proc_query_p1,
          $proc_query_p2." WHERE db NOT IN ($system_schemata,$exempt_schemata)",
          "Non-system proc dump failed"
        );
      }
    } else {
      sayError("Metadata dumper lost connection to the server");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
  }

  my $ts= Time::HiRes::time();
  local $Data::Dumper::Maxdepth= 0;
  local $Data::Dumper::Deepcopy= 1;
  my %files= ();
  foreach my $f (@files) {
    $files{$f}= 1;
    my @prev= glob("$f-*");
    foreach my $p (@prev) { move($p,$p.'.bak') unless $p =~ /\.bak$/ };
  }

  my $coll_count;
  if ($files{"$dumpdir/collations"}) {
    unless (open(COLL,"$dumpdir/collations")) {
      sayError("Couldn't open collations dump $dumpdir/collations: $!");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
    my @collations=();
    while (<COLL>) {
      chomp;
      my ($coll, $cs)= split /;/, $_;
      # TODO: maybe better solution
      if (($cs eq '\N' or $cs eq '') and ($coll =~ /^uca1400/)) {
        $cs= 'utf8mb3';
      }
      push @collations, [$coll, $cs];
    }
    close(COLL);
    unless (open(COLL,">$vardir/collations-$ts")) {
      sayError("Couldn't open collations file for writing: $!");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
    print COLL Dumper \@collations;
    close(COLL);
    $coll_count= scalar(@collations);
  }

  my $tz_count;
  if ($files{"$dumpdir/timezones"}) {
    unless (open(TZ,"$dumpdir/timezones")) {
      sayError("Couldn't open timezones dump $dumpdir/timezones: $!");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
    my @timezones=();
    while (<TZ>) {
      chomp;
      my $tz= $_;
      # TODO: maybe better solution
      push @timezones, [$tz];
    }
    close(TZ);
    unless (open(TZ,">$vardir/timezones-$ts")) {
      sayError("Couldn't open timezones file for writing: $!");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
    print TZ Dumper \@timezones;
    close(TZ);
    $tz_count= scalar(@timezones);
  }

  my ($db_count, $tbl_count, $col_count, $ind_count, $proc_count)= (0, 0, 0, 0, 0);
  foreach my $sys ('system','nonsystem') {
    # Columns, tables and index lists may be diverged, since they weren't
    # taken at exactly the same time or transactionally. We'll neeed to
    # reconcile them -- only records for tables present in col and tbl files
    # will be used
    next unless $files{"$dumpdir/$sys-db"} && $files{"$dumpdir/$sys-tables"} && $files{"$dumpdir/$sys-columns"} && $files{"$dumpdir/$sys-indexes"};
    my $meta;
    my %tabletype;
    unless (open(TBL, "$dumpdir/$sys-tables")) {
      sayError("Couldn't open $dumpdir/$sys-tables for reading: $!");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
    while (<TBL>) {
      chomp;
      my ($schema, $table, $type) = split /;/, $_;
      if    ($type eq 'BASE TABLE') { $type= 'table' }
      elsif ($type eq 'SYSTEM VERSIONED') { $type = 'versioned' }
      elsif ($type eq 'SEQUENCE') { $type = 'sequence' }
      elsif ($type eq 'VIEW' or $type eq 'SYSTEM VIEW') { $type= 'view' }
      else { $type= 'misc' };
      $meta->{$schema}={} if not exists $meta->{$schema};
      $meta->{$schema}->{$type}={} if not exists $meta->{$schema}->{$type};
      $meta->{$schema}->{$type}->{$table}={} if not exists $meta->{$schema}->{$type}->{$table};
      $meta->{$schema}->{$type}->{$table}->{COL}={} if not exists $meta->{$schema}->{$type}->{$table}->{COL};
      $meta->{$schema}->{$type}->{$table}->{IND}={} if not exists $meta->{$schema}->{$type}->{$table}->{IND};
      $tabletype{$schema.'.'.$table}= $type;
      $tbl_count++;
    }
    close(TBL);

    unless (open(COL, "$dumpdir/$sys-columns")) {
      sayError("Couldn't open $dumpdir/$sys-columns for reading: $!");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
    while (<COL>) {
      chomp;
      my ($schema, $table, $column, $key, $realtype, $maxlength) = split /;/, $_;
      my $type= $tabletype{$schema.'.'.$table};
      next unless $type;
      my $metatype= lc($realtype);
      if (
        $metatype eq 'bit' or
        $metatype eq 'tinyint' or
        $metatype eq 'smallint' or
        $metatype eq 'mediumint' or
        $metatype eq 'bigint'
      ) { $metatype= 'int' }
      elsif (
        $metatype eq 'double'
      ) { $metatype= 'float' }
      elsif (
        $metatype eq 'datetime'
      ) { $metatype= 'timestamp' }
      elsif (
        $metatype eq 'varchar' or
        $metatype eq 'binary' or
        $metatype eq 'varbinary'
      ) { $metatype= 'char' }
      elsif (
        $metatype eq 'tinyblob' or
        $metatype eq 'mediumblob' or
        $metatype eq 'longblob' or
        $metatype eq 'blob' or
        $metatype eq 'tinytext' or
        $metatype eq 'mediumtext' or
        $metatype eq 'longtext' or
        $metatype eq 'text'
      ) { $metatype= 'blob' };

      if ($key eq 'PRI') { $key= 'primary' }
      elsif ($key eq 'MUL' or $key eq 'UNI') { $key= 'indexed' }
      else { $key= 'ordinary' };
      $meta->{$schema}->{$type}->{$table}->{COL}->{$column}= [$key,$metatype,$realtype,$maxlength];
      $col_count++;
    }
    close(COL);
    unless (open(IND, "$dumpdir/$sys-indexes")) {
      sayError("Couldn't open $dumpdir/$sys-indexes for reading: $!");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
    while (<IND>) {
      chomp;
      my ($schema, $table, $column, $ind, $unique) = split /;/, $_;
      my $type= $tabletype{$schema.'.'.$table};
      next unless $type && $meta->{$schema}->{$type}->{$table}->{COL}->{$column};
      my $indtype= $tabletype{$schema.'.'.$table};
      $meta->{$schema}->{$indtype}->{$table}->{IND}->{$ind}= [$unique];
      $ind_count++;
    }
    close(IND);

    # Make sure that even empty databases (which wouldn't appear in table/index/column dumps)
    # are accounted for
    unless (open(DB, "$dumpdir/$sys-db")) {
      sayError("Couldn't open $dumpdir/$sys-db for reading: $!");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
    while (<DB>) {
      chomp;
      my $schema = $_;
      $meta->{$schema}={} if not exists $meta->{$schema};
    }
    close(DB);

    # Remove tables which have no columns
    foreach my $s (keys %$meta) {
      foreach my $tp (keys %{$meta->{$s}}) {
        foreach my $t (keys %{$meta->{$s}->{$tp}}) {
          if (scalar keys %{$meta->{$s}->{$tp}->{$t}->{COL}}) {
            my %tbl= %{$meta->{$s}->{$tp}->{$t}};
            $meta->{$s}->{tables}->{$t}= \%tbl;
          } else {
            delete $meta->{$s}->{$tp}->{$t};
            $tbl_count--;
          }
        }
      }
    }

    # Now also add procedures/functions
    # if we did it before, we would have removed them in the previous cleanup
    unless (open(PROC, "$dumpdir/$sys-proc")) {
      sayError("Couldn't open $dumpdir/$sys-proc for reading: $!");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
    while (<PROC>) {
      chomp;
      my ($schema, $proc, $type) = split /;/, $_;
      $type= lc($type);
      # paramnum will be just a placeholder for now
      $meta->{$schema}={} if not exists $meta->{$schema};
      $meta->{$schema}->{$type}={} if not exists $meta->{$schema}->{$type};
      $meta->{$schema}->{$type}->{$proc}={} if not exists $meta->{$schema}->{$type}->{$proc};
      $meta->{$schema}->{$type}->{$proc}->{paramnum}= 0;
      $proc_count++;
    }
    close(PROC);

    unless (open(META,">$vardir/$sys-metadata-$ts")) {
      sayError("Couldn't open metadata file for writing: $!");
      $status= DBSTATUS_FAILURE;
      goto METAERR;
    }
    print META Dumper $meta;
    close(META);
    $db_count+= scalar(keys %$meta);
  }

  METAERR:
  if ($status != STATUS_OK) {
    unlink @files, @waiters;
    return $status;
  }

  if (defined $self->serverVariable('max_tmp_total_space_usage')) {
    $conn->execute('SET @@global.max_tmp_total_space_usage=DEFAULT, @@max_tmp_session_space_usage=DEFAULT');
  }

#    move($f,$f."-$ts");
  unlink @waiters;
  say("Finished dumping $metadata_type metadata".($wait_for_threads ? " for $wait_for_threads waiters:" : ":").
    (defined $coll_count ? " $coll_count collations;" : "").
    (defined $tz_count ? " $tz_count timezones;" : "").
    ($db_count ? " $db_count databases, $tbl_count tables, $col_count columns, $ind_count indexes, $proc_count stored procedures" : "")
  );
  return STATUS_OK;
}
