# Gateway de desarrollo de Foll

Entrada HTTP del frontend: `http://localhost:8000`.

Hub SignalR: `http://localhost:8000/hubs/notifications`. El cliente de SignalR recibe esa URL HTTP, negocia por el gateway y utiliza WebSocket cuando está disponible. Debe proporcionar el JWT mediante su `accessTokenFactory`.

## Rutas

| Ruta pública | Servicio local |
|---|---|
| `/api/iam` | IAM :5047 |
| `/api/care`, `/api/patients` | Care :5245 |
| `/api/devices`, `/api/device-managment/debug` | Devices :5256 |
| `/api/emergency/incidents` | Emergency :5255 |
| `/api/notifications` | Notifications :5257 |
| `/api/emergency/public-location` | Notifications :5257 |
| `/hubs/notifications` | Notifications :5257 |

Se conservan ruta, query string, cuerpo, encabezado Authorization y Host público. Los servicios siguen validando JWT y permisos; Kong no pide tokens a IAM ni utiliza la llave interna de los workers.

No se publican `/internal/*`, Swagger ni health checks de los servicios. Las llamadas HTTP internas usan las URLs directas ya configuradas, y los eventos siguen pasando por RabbitMQ.

El Host público se conserva para que las URLs generadas por las API mantengan la entrada del gateway. `Notifications:PublicBaseUrl` está configurado como `http://localhost:8000`, por lo que los enlaces nuevos de ubicación también pasan por Kong. La URL pública de ubicación y la API de incidentes tienen destinos distintos y rutas específicas.

## CORS y SignalR

Orígenes autorizados: localhost y 127.0.0.1 en puertos 5173, 3000 y 4200, además de `https://foll-frontend.vercel.app`. No se usa un origen comodín con credenciales. Para otro origen del frontend, actualizar `plugins.cors.config.origins` y mantenerlo alineado con `Cors:Origins` de Notifications.

Kong resuelve los preflight OPTIONS sin pedir JWT al upstream. Se permiten Authorization, Content-Type y el encabezado X-SignalR-User-Agent. Se expone Location para las respuestas de operaciones asíncronas. La política de CORS de Notifications tiene la misma lista de orígenes; se comprobó que la respuesta a través de Kong no duplica Access-Control-Allow-Origin.

La ruta del hub conserva su prefijo y desactiva buffering. El servicio Notifications tiene timeout de 120 segundos para cubrir negociación y long polling; el proxy HTTP de Kong admite el upgrade WebSocket. No se agregó un proxy de cuerpos HTTP en las aplicaciones para transportar el hub.

## Inicio y actualización

Desde esta carpeta:

```powershell
docker compose config --quiet
docker compose run --rm --no-deps kong kong config parse /etc/kong/kong.yml
docker compose up -d kong
```

Después de editar solamente `kong.yml`, reiniciar para recargar el archivo declarativo:

```powershell
docker compose restart kong
```

El contenedor utiliza `host.docker.internal` para alcanzar los procesos .NET del host en Docker Desktop. Se comprobó con los cinco servicios ejecutados en sus puertos locales. Los puertos proxy :8000 y Admin API :8001 solo se publican en loopback. El frontend usa exclusivamente :8000.

Los cinco microservicios deben estar ejecutándose con su perfil `http` para trabajar normalmente. El gateway no inicia los procesos .NET. RabbitMQ y MQTT son infraestructura separada; Kong no sustituye a esos brokers.

## Prueba de integración del gateway

Compilar primero los cinco servicios. Desde esta carpeta:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Smoke-Test.ps1 -StartServices
```

`-StartServices` inicia temporalmente únicamente los servicios que no están escuchando, con workers y migraciones desactivados, y los detiene al terminar. Los procesos que ya estaban ejecutándose se conservan. La prueba no crea cuentas, no procesa eventos y no escribe datos de negocio; las consultas de Notifications requieren que su base ya esté preparada.

Sin ese switch, la prueba utiliza los procesos que ya estén activos:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Smoke-Test.ps1
```

Se verifican las rutas de los cinco servicios, protección JWT, preflight de todos los orígenes autorizados, rechazo CORS de un origen ajeno, ausencia de rutas internas, ruta pública de ubicación, negociación y handshake WebSocket de SignalR por Kong, y la base pública de Notifications.

Esta configuración cierra la entrada HTTP de desarrollo. No modifica contratos de negocio del frontend: por ejemplo, la eliminación de cuenta en IAM conserva su respuesta 202 y consulta de estado asíncrona.

Referencias de Kong: [CORS](https://developer.konghq.com/plugins/cors/) y [proxy HTTP/WebSocket](https://developer.konghq.com/gateway/traffic-control/proxying/).
