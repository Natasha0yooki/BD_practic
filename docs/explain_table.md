| Запрос | Время до (ms) | Время после (ms) | Ускорение | Buffers read до/после | Сканирование до → после |
|---|---|---|---|---|---|
| Q1 | 282.21 | 257.41 | x1.10 | 14026 / 7785 | Parallel Seq Scan on loan_application, Parallel Seq Scan on loan → Parallel Seq Scan on loan_application, Parallel Seq Scan on loan |
| Q2 | 95.98 | 64.81 | x1.48 | 0 / 214 | Seq Scan on loan_performance, Seq Scan on loan → Seq Scan on loan_performance |
| Q3 | 122.08 | 91.71 | x1.33 | 4161 / 0 | Parallel Seq Scan on loan, Parallel Seq Scan on loan_application → Parallel Seq Scan on loan, Parallel Seq Scan on loan_application |
| Q4 | 187.69 | 135.05 | x1.39 | 4729 / 0 | Parallel Seq Scan on loan, Parallel Seq Scan on applicant_profile → Parallel Seq Scan on loan, Parallel Seq Scan on applicant_profile |
| Q5 | 101.95 | 99.85 | x1.02 | 0 / 0 | Parallel Seq Scan on loan, Parallel Seq Scan on loan_performance → Parallel Seq Scan on loan, Parallel Seq Scan on loan_performance |
