# Время работы и ускорение Bancai на BFS

По умолчанию запускается только Bancai. Для графов `G57` и `bcspwr10`
скрипт перебирает `THREADS="1 2 4 6 8 12 14 16 20 22"` по 10 раз.
Всего 200 замеров с паузой в 1 с. Параллельные версии используют work stealing
и блок из 64 элементов. Каждый проверенный замер сразу попадает в `raw.csv`.

## Запуск в Docker

Выполните из корня проекта на машине для замеров. Нужен Docker Engine.
Интернет нужен при сборке образа. Сам скрипт ничего не скачивает и не устанавливает.
Собирайте образ на целевой архитектуре без эмуляции.

```bash
docker build -t bancai-qtree .
mkdir -p qtree-results
```

Если каталог результатов ранее создал Docker от имени root и возникает
`Permission denied`, выполните `sudo chown "$(id -u):$(id -g)" qtree-results`.

Для быстрой проверки на графе из четырёх вершин выполните

```bash
docker run --rm --ulimit stack=-1:-1 --user "$(id -u):$(id -g)" \
  -v "$PWD/qtree-results:/results" -e THREADS="1 2" -e PAUSE=0.1 \
  bancai-qtree smoke
```

Перед полным запуском убедитесь, что на машине не идёт другая серия замеров.
Запуск в фоне продолжится после выхода из SSH. Выйти из просмотра логов
можно по Ctrl+C. Команда `docker wait` выведет код завершения, при успехе это `0`.

```bash
docker run -d --name qtree-bancai --ulimit stack=-1:-1 --user "$(id -u):$(id -g)" \
  -v "$PWD/qtree-results:/results" bancai-qtree
docker logs -f qtree-bancai
docker wait qtree-bancai
```

Для другого блока добавьте `-e BLOCK_SIZE=32` перед именем образа.
Для одного графа добавьте `G57` или `bcspwr10` после имени образа.
Перед повторным запуском с тем же именем удалите завершённый контейнер
командой `docker rm qtree-bancai`. Файлы сохранятся на хосте.

### Если остался образ от сравнения с Inpla

Образ уже содержит Bancai. Можно подключить новые скрипты из корня
обновлённого проекта без пересборки. При таком запуске работает только Bancai.

```bash
docker run -d --name qtree-bancai --ulimit stack=-1:-1 --user "$(id -u):$(id -g)" \
  -v "$PWD/qtree-results:/results" \
  -v "$PWD/bench-qtree.sh:/bench/bench-qtree.sh:ro" \
  -v "$PWD/qtree_results.py:/bench/qtree_results.py:ro" \
  -e WITH_INPLA=0 bancai-qtree
docker logs -f qtree-bancai
```

### Как продолжить прерванную серию

Для продолжения добавьте перед именем образа параметр
`-e RESUME_FROM=20261222-120133-ws64-NLxt`, подставив имя старого каталога
внутри `qtree-results`. Используйте ту же машину, версии программ и параметры.
Без этого параметра серия начнётся с нуля.

Скрипт создаёт новый каталог. Для каждого графа он сверяет входной файл
и размер блока WS, копирует логи сохранённых замеров Bancai и заново
проверяет ответы. Из серии с двумя интерпретаторами берутся только замеры
Bancai. Старый CSV без столбца `status` тоже подходит. Старый каталог
остаётся без изменений.

## Результаты

Каждому пути `/results/<запуск>` в логах соответствует
`./qtree-results/<запуск>` на машине с Docker.

- `raw.csv` содержит по строке на замер. В полной серии с Bancai будет
  201 строка с заголовком. Вывод каждого процесса хранится в `logs/`.
- `summary.csv` содержит медианы десяти замеров в секундах
  (`bancai_median_s`) и ускорение (`bancai_speedup`) относительно одного
  потока. Для каждой метрики ускорение равно `T(1) / T(p)`.
- На графиках `G57.png` и `bcspwr10.png` показаны время и ускорение
  для двух метрик. Точки показывают отдельные замеры времени, линии — медианы.

Метрика `bfs_s` измеряет только последнее выражение, вызов `bfs_level`.
Метрика `total_s` суммирует время пяти выражений, включая создание входных
списков, построение матрицы и стартового вектора, а также BFS.
Таймер Bancai с флагом `-Dtime-eval=true` измеряет подготовку и исполнение
уравнений по монотонным часам. Сборка, запуск процесса, разбор, компиляция
правил и печать ответа исключены. Для CSV используются только строки `eval_ns=`.

Для каждого большого графа Python вычисляет уровни BFS по списку рёбер
независимо от Bancai. Первый однопоточный ответ сверяется с полученным
вектором, все остальные ответы сравниваются с этим проверенным результатом.
Для `smoke` ожидаются уровни `[0, 1, 1, 2]`. Проверка выполняется вне замера.
Расхождение ответов, некорректный лог, ошибка Bancai или превышение лимита
15 минут на процесс останавливают серию. Уже проверенные замеры остаются в CSV.

### Как забрать результаты

Чтобы собрать архив всех запусков вместе с CSV, PNG и логами, на машине с Docker выполните

```bash
wc -l qtree-results/*/raw.csv
tar -czf qtree-results.tar.gz qtree-results/
realpath qtree-results.tar.gz
```

На своём компьютере подставьте имя сервера и путь из `realpath`.

```bash
scp user@server:/path/to/qtree-results.tar.gz .
```

Для повторной генерации графиков в новом образе из готового CSV
укажите имя подкаталога вместо `RUN`.

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD/qtree-results:/results" \
  --entrypoint python3 bancai-qtree qtree_results.py /results/RUN
```

При необходимости сам образ можно выгрузить командой
`docker save -o bancai-qtree.tar bancai-qtree` и загрузить на совместимой
машине командой `docker load -i bancai-qtree.tar`. Результаты хранятся отдельно.

### Отчёт о втором запуске на NIVA

[Markdown](qtree-report/bancai-bfs.md) и [PDF](qtree-report/bancai-bfs.pdf)
построены из `qtree-results/NIVA-20261222-bancai/raw.csv` внутри
`qtree-results.zip`. Чтобы повторить проверку и сборку отчёта, из корня
репозитория выполните `python3 -B qtree_report.py`. Нужны Python 3.11+,
NumPy, SciPy, Matplotlib, Markdown, WeasyPrint, Pango и шрифты DejaVu.
Скрипт читает архив напрямую и сверяет каждую строку с таймерами и
независимо вычисленным вектором BFS.

В [отчёте](qtree-report/bancai-bfs.md) по [методике СПбГУ](https://github.com/spbu-se/measurements)
используются средние. В исходном `summary.csv` остаются медианы.
В [statistics.csv](qtree-report/statistics.csv) для обеих метрик приведены
выборочные стандартные отклонения, коэффициенты вариации и результаты
тестов нормальности. Границы 95%-го доверительного интервала для среднего
по Стьюденту указаны только там, где оба p-значения выше 0,05.
При 10 повторах тесты нормальности стоит считать ориентировочными.
Отдельно доступны [гистограммы](qtree-report/histograms.png) и
[графики только для BFS](qtree-report/bfs.svg).

## Запуск без Docker на Ubuntu 24.04

Положите [Zig 0.17.0](https://ziglang.org/download/) в `PATH`.
Выполните команды один раз из корня Bancai.

```bash
sudo apt update
sudo apt install git python3 python3-matplotlib
zig version
git clone https://github.com/danil-zaripov/QTreeBancai.git ../QTreeBancai
git -C ../QTreeBancai checkout a654dc3
```

Если QTreeBancai лежит в другой директории, задайте `DEPS` равным пути
к родительскому каталогу QTreeBancai.

```bash
THREADS="1 2" ./bench-qtree.sh smoke           # быстрый тест, 4 вершины
./bench-qtree.sh                               # оба графа, блок 64
BLOCK_SIZE=32 PAUSE=2 ./bench-qtree.sh G57
```

## Параметры обоих способов запуска

Укажите 1 первым в `THREADS`. Bancai собирается в режиме ReleaseFast.
При `-t 1` используется фиксированный objpool, при `-t > 1` очереди и heap
работают в режиме work stealing. `BLOCK_SIZE` задаёт 32 или 64 элемента в блоке.
Для `G57` выделяется 2²² элементов на heap, для `bcspwr10` 2²⁵.
На последнем графе однопоточный Bancai здесь занял около 5,6 ГиБ.
Следите за свободной RAM и избегайте свопинга.

На i5-14600K доступны 20 логических CPU. Точка с 22 потоками показывает,
что происходит при избытке рабочих потоков. Bancai оставляет выбор ядер
планировщику, поэтому 6 потоков не гарантируют выполнение только на 6
производительных ядрах.

## Дополнительный режим сравнения с Inpla

Для отдельного образа с обоими интерпретаторами выполните

```bash
docker build --target compare -t bancai-qtree-compare .
```

Используйте `bancai-qtree-compare` вместо `bancai-qtree` в обычной команде
запуска. В этом образе включён `WITH_INPLA=1`. При сборке стандартного образа
BuildKit пропускает сборку Inpla. Для сравнения без Docker дополнительно
подготовьте Inpla в отдельном клоне и выполните

```bash
sudo apt install build-essential flex bison patch
git clone https://github.com/Lamagraph/QTreeInpla.git ../QTreeInpla
git -C ../QTreeInpla checkout 14cc5ca
git clone -b experiments https://github.com/Lamagraph/inpla.git ../inpla
git -C ../inpla checkout 3cf3efd
git -C ../inpla apply "$PWD/inpla-timing.patch"
make -C ../inpla thread
WITH_INPLA=1 ./bench-qtree.sh
```

В режиме сравнения скрипт сверяет списки рёбер и запускает Inpla перед
Bancai. Для больших графов используются `-Xms 22 -Xmt 0` и отключённый
`OPTIMISE_IMCODE`. В полной серии в `raw.csv` будет 401 строка с заголовком.

Если Inpla завершается с ошибкой вычисления или превышает лимит 15 минут,
скрипт повторяет замер с паузой `PAUSE`, до пяти попыток вместе с первой.
Логи ошибок сохраняются в `logs/*-Inpla-failed-N.log`. После пяти неудач
Inpla получает `status=failed` с пустыми полями времени. Bancai выполняется
один раз. После этого обе строки попадают в CSV. Успешные попытки имеют
`status=ok`. Поля `attempts` и `exit_code` содержат число попыток и последний
код завершения. Прерывание пользователем или ошибка запуска останавливают серию.

В медианы входят только успешные замеры. В `summary.csv` поля `inpla_ok`
и `inpla_failed` показывают количество успешных и пропущенных замеров
из десяти. `inpla_over_bancai` равно `T_Inpla(p) / T_Bancai(p)`. Если данных нет,
показатели остаются пустыми, а на графике будет разрыв.
