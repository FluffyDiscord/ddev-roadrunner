<?php
require __DIR__ . '/../vendor/autoload.php';

use Nyholm\Psr7\Factory\Psr17Factory;
use Nyholm\Psr7\Response;
use Spiral\RoadRunner\Http\PSR7Worker;
use Spiral\RoadRunner\Worker;

$connection = new PDO('pgsql:host=db;dbname=db', 'db', 'db');
$psr7 = new PSR7Worker(Worker::create(), $f = new Psr17Factory(), $f, $f);

while (($request = $psr7->waitRequest()) !== null) {
    $tables = $connection->query("select count(*) from pg_tables where tablename = 'imported'")->fetchColumn();
    $psr7->respond(new Response(200, [], 'RoadRunner OK pid=' . getmypid() . ' imported=' . $tables));
}
