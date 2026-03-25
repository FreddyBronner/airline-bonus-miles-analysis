-- БОНУСНАЯ СИСТЕМА «МИЛИ»
-- база данных:  demo (схема bookings), версия PostgresPro от 01.09.2025
-- объём данных: ~27.5 млн сегментов (версия 2y — два года полётов)
-- автор: Оберюхтин Даниил Денисович

-- СТРУКТУРА БАЗЫ ДАННЫХ (ключевые отличия от старых версий):

--   • таблица ticket_flights переименована в segments,
--     столбец amount переименован в price
--   • столбцы departure_airport и arrival_airport находятся
--     в таблице routes, а не flights
--   • routes — темпоральная таблица: один route_no может иметь
--     несколько записей с разными периодами validity (меняются
--     раз в месяц), поэтому при соединении с flights нужно
--     учитывать validity, либо использовать distinct on (route_no),
--     если аэропорты маршрута не меняются
--   • coordinates в airports_data — тип point (не массив),
--     обращение через скобки: (dep.coordinates)[0] — долгота,
--     (dep.coordinates)[1] — широта

-- СТРАТЕГИЯ ОПТИМИЗАЦИИ:
--
--   1. тригонометрия (acos/sin/cos) считается один раз на ~7000
--      уникальных маршрутов, а не на каждый из 27.5 млн сегментов
--   2. рейсы фильтруются заранее (только status = 'Arrived')
--      и сохраняются во временную таблицу с индексом
--   3. агрегация по ticket_no на шаге 3 схлопывает 26 млн строк
--      в ~2 млн (по числу уникальных билетов), что радикально
--      ускоряет последующий group by по пассажирам
--   4. work_mem увеличен до 1 ГБ, чтобы group by и hash join
--      выполнялись в оперативной памяти, а не на диске

-- ПОРЯДОК ЗАПУСКА:

--   запрос 1 → (без drop в конце!) → запросы 2–5 → финальный drop
--   запросы 2–5 используют временную таблицу tmp_stats,
--   созданную в запросе 1


-- ЗАПРОС 1 (ОСНОВНОЙ). Два ТОП-10 с расчётом бонусов

-- цель:
--   найти по 10 пассажиров в двух категориях:
--     • «дальше всех» — по суммарной дистанции всех перелётов
--     • «чаще всех»   — по количеству совершённых перелётов
--   начислить бонусы:
--     • «дальше всех»: 100 бонусов × количество часов в пути
--     • «чаще всех»:   100 бонусов × количество перелётов
--   рассчитать эффективность: бонусы / потраченная сумма × 1000
--   (сколько бонусов приходится на каждую 1000 руб. расходов)

-- результат:
--   20 строк (10 + 10), отсортированных по категории и месту

-- увеличиваем оперативную память для сортировок и хешей
set work_mem = '1GB';

-- шаг 1: расстояния между аэропортами для каждого маршрута─

-- формула большого круга (сферическая модель Земли, R = 6371 км):
--   distance = acos(sin(φ₁)·sin(φ₂) + cos(φ₁)·cos(φ₂)·cos(Δλ)) × 6371
-- где φ — широта (coordinates[1]), λ — долгота (coordinates[0])

-- distinct on (r.route_no) нужен, потому что один маршрут может
-- иметь несколько записей с разными validity (темпоральность).
-- аэропорты при этом одинаковы — берём первую попавшуюся запись.

-- результат: ~7000 строк (по числу уникальных маршрутов), мгновенно

create temp table tmp_route_dist as
select distinct on (r.route_no)
    r.route_no,
    acos(
        sin(radians((dep.coordinates)[1])) * sin(radians((arr.coordinates)[1])) +
        cos(radians((dep.coordinates)[1])) * cos(radians((arr.coordinates)[1])) *
        cos(radians((arr.coordinates)[0]) - radians((dep.coordinates)[0]))
    ) * 6371 as distance_km
from bookings.routes        r
join bookings.airports_data dep on r.departure_airport = dep.airport_code
join bookings.airports_data arr on r.arrival_airport   = arr.airport_code
order by r.route_no;

-- индекс для быстрого join с рейсами на следующем шаге
create index on tmp_route_dist(route_no);


-- шаг 2: фильтрация рейсов со статусом 'Arrived'

-- из всех рейсов нас интересуют только завершённые — у них есть
-- actual_departure и actual_arrival, по которым мы считаем время в пути.
-- сохраняем во временную таблицу с индексом, чтобы не фильтровать
-- 27.5 млн сегментов по полной таблице flights каждый раз.

-- результат: ~124 000 строк (количество завершённых рейсов)

create temp table tmp_arrived as
select f.flight_id, f.route_no, f.actual_arrival, f.actual_departure
from bookings.flights f
where f.status = 'Arrived';

create index on tmp_arrived(flight_id);


-- шаг 3: обогащение сегментов и агрегация по билетам ──────────────────

-- это самый тяжёлый шаг (из-за которого сервер был поднят отдельно): 
-- соединяем 26 млн сегментов с рейсами
-- и маршрутами. но вместо того чтобы тащить 26 млн строк дальше,
-- сразу агрегируем по ticket_no — получаем ~2 млн строк (по числу
-- уникальных билетов). это в 13 раз меньше и радикально ускоряет
-- следующий шаг.

-- важно: идём от tmp_arrived (124 тыс.), а не от segments (26 млн),
-- чтобы postgresql использовал индекс segments_flight_id_idx
-- для поиска сегментов по flight_id.

-- для каждого билета считаем:
--   distance_km  — суммарная дистанция всех перелётов в билете
--   flight_hours — суммарное время в пути (в часах)
--   price        — суммарная стоимость всех перелётов в билете
--   flights      — количество перелётов (сегментов) в билете

create temp table tmp_seg as
select
    s.ticket_no,
    sum(rd.distance_km)   as distance_km,
    sum(extract(epoch from (f.actual_arrival - f.actual_departure)) / 3600) as flight_hours,
    sum(s.price)          as price,
    count(*)              as flights
from tmp_arrived        f
join tmp_route_dist     rd on f.route_no  = rd.route_no
join bookings.segments  s  on s.flight_id = f.flight_id
group by s.ticket_no;

-- индекс для join с таблицей tickets на следующем шаге
create index on tmp_seg(ticket_no);


-- шаг 4: агрегация по пассажирам

-- соединяем билеты с таблицей tickets, чтобы получить passenger_id
-- и passenger_name. один пассажир может иметь несколько билетов
-- (прямой + обратный, разные бронирования), поэтому суммируем
-- все показатели по passenger_id + passenger_name.

-- результат: ~11.7 млн строк (уникальные пассажиры)

create temp table tmp_stats as
select
    t.passenger_id,
    t.passenger_name,
    sum(ts.flights)::int                        as total_flights,
    round(sum(ts.distance_km)::numeric)         as total_distance_km,
    round(sum(ts.flight_hours)::numeric, 1)     as total_hours,
    sum(ts.price)                               as total_spent
from tmp_seg            ts
join bookings.tickets   t on ts.ticket_no = t.ticket_no
group by t.passenger_id, t.passenger_name;


-- шаг 5: финальный результат — два ТОП-10

-- первый select: категория «дальше всех» (ТОП-10 по total_distance_km)
--   бонус = часы в пути × 100
-- второй select: категория «чаще всех» (ТОП-10 по total_flights)
--   бонус = количество перелётов × 100
-- union all объединяет обе выборки
-- коэффициент «бон/1000₽» показывает эффективность программы
-- для каждого пассажира: чем выше — тем больше бонусов на рубль

(select 'дальше всех' as категория,
        row_number() over (order by total_distance_km desc) as место,
        passenger_name as пассажир,
        total_flights  as перелётов,
        total_distance_km as "дистанция (км)",
        total_hours    as "часы в пути",
        total_spent    as "потрачено (₽)",
        round(total_hours * 100) as бонусов,
        round(total_hours * 100 / nullif(total_spent, 0) * 1000, 2) as "бон/1000₽"
 from tmp_stats order by total_distance_km desc limit 10)
union all
(select 'чаще всех',
        row_number() over (order by total_flights desc),
        passenger_name, total_flights,
        total_distance_km, total_hours,
        total_spent,
        total_flights * 100,
        round(total_flights * 100.0 / nullif(total_spent, 0) * 1000, 2)
 from tmp_stats order by total_flights desc limit 10)
order by категория, место;

-- ЗАПРОС 2. Распределение по классам обслуживания (ТОП-пассажиры)

-- цель:
--   узнать, в каких классах (Economy / Comfort / Business) летают
--   пассажиры из обоих ТОП-10. если большинство — в Economy, можно
--   предложить повышение класса за бонусные мили (upsell).
--   если в Business — бонусы лучше конвертировать в другие привилегии.

-- логика:
--   1. cte top_passengers: объединяем оба ТОП-10 (union убирает дубли)
--   2. присоединяем их билеты → сегменты → рейсы
--   3. группируем по fare_conditions

-- результат:
--   economy: 217 сегментов (81%), business: 33 (12%), comfort: 19 (7%)

with top_passengers as (
    (select passenger_id from tmp_stats order by total_distance_km desc limit 10)
    union
    (select passenger_id from tmp_stats order by total_flights desc limit 10)
)
select
    s.fare_conditions                    as "класс обслуживания",
    count(*)                             as "кол-во сегментов",
    round(avg(s.price)::numeric, 2)      as "средняя цена (₽)",
    sum(s.price)                         as "общая выручка (₽)"
from top_passengers tp
join bookings.tickets t          on tp.passenger_id = t.passenger_id
join bookings.segments s         on t.ticket_no     = s.ticket_no
join bookings.flights f          on s.flight_id     = f.flight_id
where f.status = 'Arrived'
group by s.fare_conditions
order by "кол-во сегментов" desc;

-- ЗАПРОС 3. Сравнение ТОП-10 vs все пассажиры

-- цель:
--   показать, насколько «дальние» пассажиры отличаются от среднего.
--   это помогает калибровать бонусные ставки: если ТОП слишком сильно
--   отличается, множитель можно уменьшить для справедливости.

-- логика:
--   первый select: средняя дистанция рейса и среднее кол-во рейсов
--   по ВСЕМ пассажирам в базе
--   второй select: те же метрики для ТОП-10 по дистанции

-- результат:
--   все: 969 км/рейс, 2.2 рейса
--   ТОП-10: 9 193 км/рейс, 7.8 рейсов — в 9.5× дальше, в 3.5× чаще

with top10_dist as (
    select passenger_id from tmp_stats order by total_distance_km desc limit 10
)
select
    'все пассажиры'           as "группа",
    count(*)                  as "пассажиров",
    round(avg(total_distance_km / nullif(total_flights, 0))::numeric) as "ср. дистанция рейса (км)",
    round(avg(total_flights)::numeric, 1) as "ср. кол-во рейсов"
from tmp_stats
union all
select
    'ТОП-10 по дистанции',
    count(*),
    round(avg(ts.total_distance_km / nullif(ts.total_flights, 0))::numeric),
    round(avg(ts.total_flights)::numeric, 1)
from tmp_stats ts
join top10_dist td on ts.passenger_id = td.passenger_id;

-- ЗАПРОС 4. Оценка бюджета при масштабировании на всех пассажиров

-- цель:
--   оценить, сколько бонусов потребуется, если программу распространить
--   на всех пассажиров (а не только на ТОП-20). это критически важно
--   для финансового департамента при принятии решения о масштабировании.

-- логика:
--   агрегируем total_flights и total_hours по всем пассажирам в tmp_stats,
--   умножаем на 100 (бонусный множитель)

-- результат:
--   11.7 млн пассажиров, 26.3 млн перелётов, 47.6 млн часов
--   бюджет: ~2.6 млрд (по перелётам) или ~4.8 млрд (по часам)
--   вывод: пилот на 20 пассажирах — правильный подход

select
    count(*)                             as "всего пассажиров",
    sum(total_flights)                   as "всего перелётов",
    round(sum(total_hours)::numeric)     as "всего часов полёта",
    sum(total_flights) * 100             as "бюджет: 100/перелёт",
    round(sum(total_hours) * 100)        as "бюджет: 100/час",
    round(greatest(
        sum(total_flights) * 100,
        sum(total_hours) * 100
    )::numeric)                          as "макс. бюджет (бонусов)"
from tmp_stats;
-- ЗАПРОС 5. Топ-10 маршрутов VIP-пассажиров

-- цель:
--   определить, какие маршруты предпочитают пассажиры из обоих ТОП-10.
--   эти маршруты — кандидаты для таргетированных промо-акций:
--   повышение класса, дополнительные мили за лояльность.

-- логика:
--   1. cte top_passengers: объединяем оба ТОП-10
--   2. находим все их сегменты через tickets → segments
--   3. через tmp_arrived и routes получаем аэропорты
--   4. используем темпоральное соединение routes.validity @> scheduled_departure
--   5. группируем по маршруту, сортируем по количеству рейсов

-- результат:
--   лидируют маршруты тихоокеанско-американского коридора
--   (Окленд ↔ Ванкувер ↔ Лас-Вегас ↔ Лос-Анджелес ↔ Катманду)
--   и китайские внутренние рейсы (Шанхай ↔ Пекин, Чунцин ↔ Чэнду)

with top_passengers as (
    (select passenger_id from tmp_stats order by total_distance_km desc limit 10)
    union
    (select passenger_id from tmp_stats order by total_flights desc limit 10)
)
select
    (dep.airport_name ->> 'ru') || ' → ' || (arr.airport_name ->> 'ru')  as "маршрут",
    (dep.city ->> 'ru') || ' → ' || (arr.city ->> 'ru')                  as "города",
    count(*)                                                               as "кол-во рейсов",
    round(rd.distance_km::numeric)                                         as "дистанция (км)"
from top_passengers tp
join bookings.tickets t          on tp.passenger_id = t.passenger_id
join bookings.segments s         on t.ticket_no     = s.ticket_no
join tmp_arrived f               on s.flight_id     = f.flight_id
join tmp_route_dist rd           on f.route_no      = rd.route_no
join bookings.routes r           on f.route_no      = r.route_no
    and r.validity @> (select min(scheduled_departure) from bookings.flights where flight_id = f.flight_id)
join bookings.airports_data dep  on r.departure_airport = dep.airport_code
join bookings.airports_data arr  on r.arrival_airport   = arr.airport_code
group by (dep.airport_name ->> 'ru'), (arr.airport_name ->> 'ru'),
         (dep.city ->> 'ru'), (arr.city ->> 'ru'),
         rd.distance_km
order by count(*) desc
limit 10;