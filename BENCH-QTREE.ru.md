# Сравнение Inpla и Bancai на BFS

По умолчанию для графов
`G57` и `bcspwr10` скрипт перебирает `THREADS="1 2 4 6 8 12 14 16 20 22"`.
Каждый интерпретатор выполняет по 10 запусков на каждую точку.
Всего 400 запусков с паузой в 1 с.
Для запуска через Docker на машине нужен только Docker Engine. Интернет
нужен при сборке образа. Сам скрипт ничего не скачивает и не устанавливает.

## Docker

Выполните из корня проекта на машине для замеров. Образ содержит Inpla
из `experiments` (`3cf3efd`) с патчем таймера, обе версии QTree, Matplotlib
и два готовых бинарника Bancai для блоков 32 и 64. `OPTIMISE_IMCODE`
остаётся выключенным. Собирайте образ на целевой архитектуре без эмуляции.

```bash
docker build -t bancai-qtree .
mkdir -p qtree-results
```

Для проверки на графе из четырёх вершин выполните

```bash
docker run --rm --ulimit stack=-1:-1 --user "$(id -u):$(id -g)" \
  -v "$PWD/qtree-results:/results" -e THREADS="1 2" -e PAUSE=0.1 \
  bancai-qtree smoke
```

Полный запуск в фоне продолжится после выхода из SSH. Выйти из просмотра
логов можно по Ctrl+C. Команда `docker wait` выведет код завершения, при
успехе это `0`.

```bash
docker run -d --name qtree --ulimit stack=-1:-1 --user "$(id -u):$(id -g)" \
  -v "$PWD/qtree-results:/results" bancai-qtree
docker logs -f qtree
docker wait qtree
```

Для другого блока добавьте `-e BLOCK_SIZE=32` перед именем образа.
Для одного графа добавьте `G57` или `bcspwr10` после имени образа.
Перед повторным запуском с тем же именем удалите завершённый контейнер
командой `docker rm qtree`. Файлы сохранятся на хосте.

### Как забрать результаты

Каждому пути `/results/<запуск>` в логах соответствует
`./qtree-results/<запуск>` на машине с Docker. У каждого запуска свой
каталог. `raw.csv` пополняется после каждой проверенной пары замеров.
В полной серии в нём будет 401 строка с заголовком. Чтобы собрать архив
всех запусков вместе с CSV, PNG и логами, на машине с Docker выполните

```bash
wc -l qtree-results/*/raw.csv
tar -czf qtree-results.tar.gz qtree-results/
realpath qtree-results.tar.gz
```

На своём компьютере подставьте имя сервера и путь из `realpath`.

```bash
scp user@server:/path/to/qtree-results.tar.gz .
```

Для повторной генерации графиков из готового CSV без запуска интерпретаторов
укажите имя подкаталога вместо `RUN`.

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD/qtree-results:/results" \
  --entrypoint python3 bancai-qtree qtree_results.py /results/RUN
```

При необходимости сам образ можно выгрузить командой
`docker save -o bancai-qtree.tar bancai-qtree` и загрузить на совместимой
машине командой `docker load -i bancai-qtree.tar`. Результаты хранятся отдельно.

## Запуск без Docker на Ubuntu 24.04

Положите [Zig 0.17.0](https://ziglang.org/download/) в `PATH`.
Выполните команды один раз из корня Bancai. Для Inpla используйте
отдельный клон, так как патч меняет его таймер и отключает счётчик взаимодействий.

```bash
sudo apt update
sudo apt install git build-essential flex bison patch python3 python3-matplotlib
zig version

git clone https://github.com/danil-zaripov/QTreeBancai.git ../QTreeBancai
git -C ../QTreeBancai checkout a654dc3
git clone https://github.com/Lamagraph/QTreeInpla.git ../QTreeInpla
git -C ../QTreeInpla checkout 14cc5ca
git clone -b experiments https://github.com/Lamagraph/inpla.git ../inpla
git -C ../inpla checkout 3cf3efd
git -C ../inpla apply "$PWD/inpla-timing.patch"
make -C ../inpla thread
```

[QTreeInpla](https://github.com/Lamagraph/QTreeInpla/tree/14cc5ca/scripts)
содержит скрипты для замеров Inpla и извлечения данных через F#.
Здесь один сценарий сравнивает оба интерпретатора. Для него .NET не нужен.
Если все три клона лежат в другой директории, задайте `DEPS=/путь/к/ней`.

### Команды без Docker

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
Inpla запускается с `-Xms 22 -Xmt 0` на больших графах, его расход памяти
растёт с числом потоков. Следите за свободной RAM и избегайте свопинга.

## Как читать результаты

На i5-14600K доступны 20 логических CPU. Точка с 22 потоками показывает,
что происходит при избытке рабочих потоков. Inpla в Linux привязывает их
к CPU по порядку, а Bancai оставляет выбор планировщику. Поэтому 6 потоков
не гарантируют выполнение только на 6 производительных ядрах.

Каждый запуск создаёт каталог в `qtree-results/`. В `raw.csv` одна строка
на процесс, в `summary.csv` медианы и отношения, в `<граф>.png` линии
медиан и точки отдельных замеров. Повторно построить отчёт можно командой
`python3 qtree_results.py qtree-results/<каталог>`.

- `bfs_s` измеряет только последнее выражение, вызов `bfs_level`.
- `total_s` суммирует время пяти выражений, включая создание входных списков,
  построение матрицы и стартового вектора, а также BFS.
- Ускорение каждого интерпретатора равно `T(1) / T(p)` для выбранной метрики.
  `inpla_over_bancai` равно `T_Inpla(p) / T_Bancai(p)`. Значение 2 означает,
  что Bancai затратил вдвое меньше времени на том же числе потоков.

Оба таймера измеряют прошедшее время по монотонным часам. Сборка, запуск
процесса, разбор, компиляция правил и печать ответа исключены. Bancai
с флагом `-Dtime-eval=true` измеряет подготовку и исполнение уравнения.
В [Inpla](https://github.com/Lamagraph/inpla/blob/3cf3efd/src/inpla.y)
отсчёт начинается перед исполнением готового кода и заканчивается,
когда последний рабочий поток переходит в ожидание. Синхронизация во время
работы учитывается. Для CSV используются только строки `eval_ns=`.

Скрипт сверяет списки рёбер и сравнивает все ответы с первым однопоточным
ответом Inpla. При расхождении, ошибке или превышении лимита 15 минут
на процесс он останавливается. Уже проверенные пары остаются в `raw.csv`,
вывод каждого процесса лежит в `logs/`.
