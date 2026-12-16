# Copyright (c) 2026, MariaDB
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
#
# Selects the DBI driver used to connect to MariaDB: DBD::MariaDB
# if it is installed, otherwise DBD::mysql. If neither is available,
# loading the driver fails with a clear message.
#
# The two drivers differ only in the DSN name ("dbi:MariaDB" vs "dbi:mysql")
# and in the prefix of driver-specific connection options and handle attributes
# (mariadb_info vs mysql_info). All code which builds DSNs or touches
# such options/attributes should go through the functions below,
# using the driver-neutral name (e.g. 'info' rather than 'mariadb_info').
#
# The choice can be forced with the environment variable
# RQG_DBI_DRIVER=MariaDB|mysql (the driver must still be installed).
#
########################################################################

package DBIDriver;

use strict;
use base 'Exporter';
use Carp;

our @EXPORT = ('dbi_driver', 'dbi_attr', 'dbi_dsn');

my $driver;

# Returns 'MariaDB' or 'mysql'; croaks if there is no usable driver
sub dbi_driver {
  return $driver if defined $driver;
  my @candidates= ($ENV{RQG_DBI_DRIVER} ? ($ENV{RQG_DBI_DRIVER}) : ('MariaDB', 'mysql'));
  foreach my $d (@candidates) {
    croak("Unknown DBI driver '$d' in RQG_DBI_DRIVER, expected MariaDB or mysql")
      unless $d eq 'MariaDB' or $d eq 'mysql';
    if (eval "require DBD::$d; 1") {
      return $driver= $d;
    }
  }
  croak("Neither DBD::MariaDB nor DBD::mysql is installed (or the requested one, if RQG_DBI_DRIVER is set), "
       ."cannot connect to the server. Please install DBD::MariaDB (libdbd-mariadb-perl)"
       .($ENV{RQG_DBI_DRIVER} ? '' : " or DBD::mysql (libdbd-mysql-perl)"));
}

# Name of a driver-specific attribute or option, e.g.
# dbi_attr('info') is 'mariadb_info' or 'mysql_info'
sub dbi_attr {
  return (dbi_driver() eq 'MariaDB' ? 'mariadb_' : 'mysql_').$_[0];
}

# Builds a DSN: dbi_dsn(host => ..., port => ..., user => ..., server_prepare => 1, ...)
# host, port and user are generic DSN parts; all other keys are driver-specific
# options, given without the driver prefix, they are skipped if the value is undef.
# local_infile is always enabled, as RQG uses LOAD DATA LOCAL INFILE.
sub dbi_dsn {
  my %p= (local_infile => 1, @_);
  my $dsn= 'dbi:'.dbi_driver();
  foreach my $k ('host', 'port', 'user') {
    $dsn.= ":$k=".delete($p{$k}) if defined $p{$k};
  }
  foreach my $k (sort keys %p) {
    $dsn.= ':'.dbi_attr($k).'='.$p{$k} if defined $p{$k};
  }
  return $dsn;
}

1;
