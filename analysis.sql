-- Витрина признаков покупателей для текущей сессии.
CREATE TEMP VIEW product_user_features AS
WITH first_payment_type AS (
    SELECT
        u.user_id,
        u.region,
        MAX(CASE
            WHEN op.payment_type = 'денежный перевод' AND op.payment_sequential = 1
                THEN 1
            ELSE 0
        END) AS used_money_transfer
    FROM ds_ecom.order_payments op
    LEFT JOIN ds_ecom.orders o USING(order_id)
    LEFT JOIN ds_ecom.users u USING(buyer_id)
    WHERE o.order_status = 'Доставлено'
    GROUP BY u.user_id, u.region
),
promo_orders AS (
    SELECT
        u.user_id,
        u.region,
        op.order_id,
        MAX(CASE
            WHEN op.payment_type = 'промокод'
                THEN 1
            ELSE 0
        END) AS used_promo
    FROM ds_ecom.order_payments op
    LEFT JOIN ds_ecom.orders o USING(order_id)
    LEFT JOIN ds_ecom.users u USING(buyer_id)
    WHERE o.order_status = 'Доставлено'
    GROUP BY u.user_id, u.region, op.order_id
),
count_order_promo AS (
    SELECT
        p.user_id,
        p.region,
        SUM(p.used_promo) AS num_orders_with_promo
    FROM promo_orders p
    GROUP BY p.user_id, p.region
),
installment_orders AS (
    SELECT
        u.user_id,
        u.region,
        op.order_id,
        MAX(CASE
            WHEN op.payment_installments > 1
                THEN 1
            ELSE 0
        END) AS used_installment
    FROM ds_ecom.order_payments op
    LEFT JOIN ds_ecom.orders o USING(order_id)
    LEFT JOIN ds_ecom.users u USING(buyer_id)
    WHERE o.order_status = 'Доставлено'
    GROUP BY u.user_id, u.region, op.order_id
),
count_installment_orders AS (
    SELECT
        i.user_id,
        i.region,
        SUM(i.used_installment) AS num_installment_orders,
        MAX(i.used_installment) AS used_installments
    FROM installment_orders i
    GROUP BY i.user_id, i.region
),
fulprice_order AS (
    SELECT
        oi.order_id,
        SUM(oi.price) + SUM(oi.delivery_cost) AS total_order_cost
    FROM ds_ecom.order_items oi
    LEFT JOIN ds_ecom.orders o USING(order_id)
    WHERE o.order_status = 'Доставлено'
    GROUP BY oi.order_id
),
order_ratings AS (
    SELECT
        orv.order_id,
        AVG(CASE
            WHEN review_score BETWEEN 10 AND 50 THEN review_score / 10
            ELSE review_score
        END) AS avg_normalized_review_score
    FROM ds_ecom.order_reviews orv
    WHERE review_score IS NOT NULL
    GROUP BY orv.order_id
),
top_regions AS (
    SELECT u.region
    FROM ds_ecom.users u
    LEFT JOIN ds_ecom.orders o USING(buyer_id)
    GROUP BY u.region
    ORDER BY COUNT(o.order_id) DESC
    LIMIT 3
),
user_orders AS (
    SELECT *
    FROM ds_ecom.orders o
    WHERE o.order_status IN ('Доставлено', 'Отменено')
),
user_stats AS (
    SELECT
        u.user_id,
        u.region,
        MIN(o.order_purchase_ts) AS first_order_ts,
        MAX(o.order_purchase_ts) AS last_order_ts,
        MAX(o.order_purchase_ts) - MIN(o.order_purchase_ts) AS lifetime
    FROM ds_ecom.users u
    LEFT JOIN user_orders o ON u.buyer_id = o.buyer_id
    WHERE u.region IN (SELECT region FROM top_regions)
      AND o.order_purchase_ts IS NOT NULL
    GROUP BY u.user_id, u.region
),
customer_order_info AS (
    SELECT
        u.user_id,
        u.region,
        COUNT(DISTINCT o.order_id) AS total_orders,
        AVG(ort.avg_normalized_review_score) AS avg_order_rating,
        COUNT(CASE WHEN ort.avg_normalized_review_score IS NOT NULL THEN 1 END) AS num_orders_with_rating,
        COUNT(CASE WHEN o.order_status = 'Отменено' THEN 1 END) AS num_canceled_orders,
        CASE
            WHEN COUNT(o.order_id) > 0
            THEN COUNT(CASE WHEN o.order_status = 'Отменено' THEN 1 END) * 1.0 / COUNT(o.order_id)
            ELSE 0
        END AS canceled_orders_ratio,
        MAX(CASE WHEN o.order_status = 'Отменено' THEN 1 ELSE 0 END) AS used_cancel
    FROM ds_ecom.users u
    LEFT JOIN user_orders o ON u.buyer_id = o.buyer_id
    LEFT JOIN order_ratings ort ON o.order_id = ort.order_id
    WHERE u.region IN (SELECT region FROM top_regions)
    GROUP BY u.user_id, u.region
),
payment_information AS (
    SELECT
        u.user_id,
        u.region,
        SUM(f.total_order_cost) AS total_order_costs,
        ROUND(AVG(f.total_order_cost), 2) AS avg_order_cost
    FROM ds_ecom.users u
    LEFT JOIN user_orders o ON u.buyer_id = o.buyer_id
    LEFT JOIN fulprice_order f ON o.order_id = f.order_id
    WHERE u.region IN (SELECT region FROM top_regions)
    GROUP BY u.user_id, u.region
),
final_mart AS (
    SELECT
        us.user_id,
        us.region,
        us.first_order_ts,
        us.last_order_ts,
        us.lifetime,
        coi.total_orders,
        coi.avg_order_rating,
        coi.num_orders_with_rating,
        coi.num_canceled_orders,
        coi.canceled_orders_ratio,
        pi.total_order_costs,
        pi.avg_order_cost,
        cio.num_installment_orders,
        cop.num_orders_with_promo,
        -- Вспомогательные бинарные признаки
        fpt.used_money_transfer,
        cio.used_installments,
        coi.used_cancel
    FROM user_stats us
    LEFT JOIN customer_order_info coi ON us.user_id = coi.user_id AND us.region = coi.region
    LEFT JOIN payment_information pi ON us.user_id = pi.user_id AND us.region = pi.region
    LEFT JOIN count_installment_orders cio ON us.user_id = cio.user_id AND us.region = cio.region
    LEFT JOIN count_order_promo cop ON us.user_id = cop.user_id AND us.region = cop.region
    LEFT JOIN first_payment_type fpt ON us.user_id = fpt.user_id AND us.region = fpt.region
)
SELECT *
FROM  final_mart;

-- Аналитические запросы к витрине.

-- Задача 1. Сегментация пользователей

WITH division_into_segments AS (
    SELECT
        user_id,
        region,
        total_orders,
        total_order_costs,
        avg_order_cost,
        CASE
            WHEN total_orders = 1 THEN '1 заказ'
            WHEN total_orders BETWEEN 2 AND 5 THEN '2—5 заказов'
            WHEN total_orders BETWEEN 6 AND 10 THEN '6–10 заказов'
            WHEN total_orders >= 11 THEN '11 и более заказов'
            ELSE 'Неизвестно'
        END AS order_segment
    FROM product_user_features puf
),
segment_stats AS (
    SELECT
        dis.order_segment,
        COUNT(DISTINCT dis.user_id) AS unique_user_count,
        ROUND(AVG(dis.total_orders)::numeric, 1) AS avg_orders_per_user,
        ROUND(
            (SUM(dis.total_order_costs) / SUM(dis.total_orders))::numeric,
            1
        ) AS weighted_avg_order_cost
    FROM division_into_segments dis
    GROUP BY dis.order_segment
)
SELECT
    ss.order_segment,
    ss.unique_user_count,
    ss.avg_orders_per_user,
    ss.weighted_avg_order_cost,
    ROUND(
        (ss.unique_user_count * 100.0 / SUM(ss.unique_user_count) OVER())::numeric,
        1
    ) AS user_percentage
FROM segment_stats ss
ORDER BY
    CASE ss.order_segment
        WHEN '1 заказ' THEN 1
        WHEN '2—5 заказов' THEN 2
        WHEN '6–10 заказов' THEN 3
        WHEN '11 и более заказов' THEN 4
        ELSE 5
    END;
/* Выводы
 1. Подавляющее большинство пользователей (97%) совершили всего один заказ.
 Потенциал роста: фокус на удержание и повторные покупки
 2.Новые клиенты тратят больше - возможно, пробуют сервис с дорогими покупками.
*/

-- Задача 2. Ранжирование пользователей

SELECT *
FROM product_user_features puf
WHERE puf.total_orders > 2
ORDER BY puf.avg_order_cost DESC
LIMIT 15;

/* Выводы
 1. Москва доминирует в топе по среднему чеку.
Региональные различия в покупательской способности.
2. Небольшое количество заказов при высоких чеках.
Небольшое количество заказов при высоких чеках.
3. Несмотря на высокую платежеспособность, клиенты редко используют промокоды.
Потенциал: Разработать эксклюзивные промо-механики для VIP-клиентов
4. Средний чек покупателей из топ-15 превышает средние значения по их сегментам в 2-4 раза

*/

-- Задача 3. Статистика по регионам.

SELECT
    puf.region,
    COUNT(puf.user_id) AS total_customers,
    SUM(puf.total_orders) AS total_orders,
    ROUND(AVG(puf.avg_order_cost), 3) AS avg_order_cost,
    ROUND(SUM(puf.num_installment_orders) * 100.0 / SUM(puf.total_orders), 3) || '%' AS installment_orders_ratio,
    ROUND(SUM(puf.num_orders_with_promo) * 100.0 / SUM(puf.total_orders), 3) || '%' AS promo_orders_ratio,
    ROUND(AVG(puf.used_cancel) * 100, 1) || '%' AS customers_with_cancel_ratio
FROM product_user_features puf
GROUP BY puf.region
ORDER BY puf.region;

/* Выводы
1.Москва доминирует по объему (в 3+ раза больше других регионов).
2.Парадокс: Москва имеет наибольшее количество клиентов, но наименьший средний чек.
Потенциал роста: Изучить лучшие практики и масштабировать на все регионы
3. Крайне низкое использование промо во всех регионах.
Потенциал роста: Адаптировать промо-стратегию.

*/

-- Задача 4. Активность пользователей по первому месяцу заказа в 2023 году

SELECT
    EXTRACT(MONTH FROM puf.first_order_ts) AS registration_month,
    COUNT(DISTINCT puf.user_id) AS unique_customers,
    SUM(puf.total_orders) AS total_orders,
    ROUND(AVG(puf.avg_order_cost), 3) AS avg_order_cost,
    ROUND(AVG(puf.avg_order_rating), 3) AS avg_order_rating,
    ROUND(SUM(puf.used_money_transfer) * 1.0 / COUNT(puf.user_id), 3) AS money_transfer_users_percent,
    FLOOR(AVG(EXTRACT(EPOCH FROM puf.lifetime)) / 86400) || ' дней ' ||
    FLOOR((AVG(EXTRACT(EPOCH FROM puf.lifetime)) % 86400) / 3600) || ' часов' AS avg_activity_duration
FROM product_user_features puf
WHERE EXTRACT(YEAR FROM puf.first_order_ts) = 2023
GROUP BY EXTRACT(MONTH FROM puf.first_order_ts)
ORDER BY registration_month;
/* Выводы
 1.Значительный рост притока новых клиентов к концу года.
 2.Пик в ноябре - возможно, влияние предновогодних покупок и Black Friday.
 3.Увеличение среднего чека на 15-20% к концу года.
 Сентябрь-декабрь - стабильно высокие чеки (3,100+ руб.).
*/
