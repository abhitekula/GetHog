// The split-flap board. The page is complete without this file: the letters
// are already in the HTML, and this only turns them.
{
    const letters = " ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:";
    const calm = matchMedia("(prefers-reduced-motion: reduce)");
    const half = (side, letter) => {
        const face = document.createElement("i");
        face.className = side;
        face.dataset.l = letter;
        return face;
    };

    const reads = (cell) => cell.querySelector(":scope > .down").dataset.l;
    const show = (cell, letter) => {
        for (const face of cell.querySelectorAll(":scope > i")) face.dataset.l = letter;
    };

    // One flap falling from the current letter to the next.
    const turn = (cell, next, duration) => {
        const now = reads(cell);
        const flap = document.createElement("span");
        flap.className = "turn";
        flap.append(half("up", now), half("down", next));
        cell.append(flap);
        cell.querySelector(":scope > .up").dataset.l = next;
        const fall = flap.animate(
            [{ transform: "rotateX(0deg)" }, { transform: "rotateX(-180deg)" }],
            { duration, easing: "cubic-bezier(0.5, 0, 0.9, 0.6)" }
        );
        return fall.finished.then(() => {
            show(cell, next);
            flap.remove();
        });
    };

    const spin = async (cell, target, turns, delay) => {
        await new Promise((done) => setTimeout(done, delay));
        const end = letters.indexOf(target);
        for (let left = turns; left >= 0; left -= 1) {
            const at = (end - left + letters.length) % letters.length;
            await turn(cell, letters[at], left ? 64 : 150);
        }
        show(cell, target);
    };

    // Two minutes is the promise, so the board counts them down.
    const boards = [...document.querySelectorAll(".flaps")];
    const setDue = (text, turns) => {
        for (const board of boards) {
            [...board.querySelectorAll(".due")].forEach((cell, index) => {
                const letter = text[index];
                if (reads(cell) === letter && turns < 2) return;
                if (calm.matches || !board.offsetParent) show(cell, letter);
                else spin(cell, letter, turns, index * 60);
            });
        }
    };
    setDue("2 MIN", 6);
    setTimeout(setDue, 60000, "1 MIN", 1);
    setTimeout(setDue, 120000, "NOW  ", 1);

    for (const board of boards) {
        const cells = [...board.children];
        const columns = getComputedStyle(board).gridTemplateColumns.split(" ").length;
        cells.forEach((cell, index) => {
            const letter = reads(cell);
            if (letter === " " || calm.matches || !board.offsetParent || cell.classList.contains("due")) return;
            const column = index % columns;
            spin(cell, letter, 4 + ((index * 7) % 5), column * 28);
        });
    }

    // Previous and next stop.
    const train = document.querySelector(".train");
    const buttons = [...document.querySelectorAll(".controls button")];
    const step = (by) => train.scrollBy({ left: by * train.querySelector(".car").offsetWidth, behavior: calm.matches ? "auto" : "smooth" });
    const settle = () => {
        buttons[0].disabled = train.scrollLeft < 8;
        buttons[1].disabled = train.scrollLeft > train.scrollWidth - train.clientWidth - 8;
    };
    buttons.forEach((button) => button.addEventListener("click", () => step(Number(button.dataset.step))));
    train.addEventListener("scroll", settle, { passive: true });
    train.addEventListener("keydown", (event) => {
        if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
        event.preventDefault();
        step(event.key === "ArrowRight" ? 1 : -1);
    });
    settle();
}
