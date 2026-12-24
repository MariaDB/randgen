# Copyright (c) 2025, 2026 MariaDB
#
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License
# as published by the Free Software Foundation; either version 2
# of the License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.


###################################################################
# Fast crash/restart cycles.
# Every time the reporter is called (every 10 seconds) it kills the
# server and restarts it $CYCLES times in a row, letting the
# workers run for a random 1.5 .. 3.5 seconds after each restart.
# It fails the test if the server does not start.
###################################################################

package GenTest::Reporter::RapidCrashRecovery;

require Exporter;
@ISA = qw(GenTest::Reporter);

use strict;
use GenUtil;
use GenTest;
use Constants;
use GenTest::Reporter;
use POSIX;

use DBServer::MariaDB;

my $first_reporter;
use constant CYCLES => 3;

sub monitor {
  my $reporter = shift;
  $first_reporter = $reporter if not defined $first_reporter;
  return STATUS_OK if $reporter ne $first_reporter;

  my $server= $reporter->properties->server_specific->{1}->{server};

  foreach my $i (1..CYCLES) {
    select(undef, undef, undef, 1.5 + rand(2));
    say("RapidCrashRecovery: Killing the server at port ".$server->port());
    my $status= $server->startPlannedDowntime('KILL',60);
    if ($status != STATUS_OK) {
      sayError("RapidCrashRecovery: Attempt to stop the server ended with an error, aborting the test");
      $server->setFinalDowntime();
      return $status;
    }
    $server->setStartDirty(1);
    say("RapidCrashRecovery: Restarting the server at port ".$server->port());
    $status= $server->startServer;
    $server->endPlannedDowntime();
    if ($status != STATUS_OK) {
      sayError("RapidCrashRecovery: Server failed to start");
      return $status;
    }
  }
  return STATUS_OK;
}

sub report {
  return STATUS_OK;
}

sub type {
  return REPORTER_TYPE_PERIODIC;
}

1;
