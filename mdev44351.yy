# Many concurrent writers insert rows of mixed sizes, so that binlog records
# regularly span page and file boundaries; thread 1 additionally forces
# InnoDB checkpoints.

query_init:
  CREATE TABLE IF NOT EXISTS test.t1 ( id INT AUTO_INCREMENT PRIMARY KEY, b LONGBLOB ) ENGINE=InnoDB ;

query:
  INSERT INTO test.t1 ( b ) VALUES ( REPEAT( 'x', blob_size ) ) ;

blob_size:
  100 | 5000 | 60000 | 150000 | 200000 ;

thread1:
  SELECT SLEEP( 0.4 ) ;; SET GLOBAL innodb_log_checkpoint_now = 1 ;
