// Plain ES module LiveView hooks (no bundler, no colocated hooks).

export const Hooks = {
  ThemeSync: {
    mounted() {
      const theme = this.el.dataset.theme || "light";
      document.documentElement.setAttribute("data-theme", theme);
    },
    updated() {
      const theme = this.el.dataset.theme || "light";
      document.documentElement.setAttribute("data-theme", theme);
    },
  },

  KeyboardShortcuts: {
    mounted() {
      this._onKeyDown = (event) => {
        if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "k") {
          event.preventDefault();
          this.pushEvent("toggle_palette", {});
        } else if (event.key === "Escape") {
          this.pushEvent("close_palette", {});
        }
      };
      window.addEventListener("keydown", this._onKeyDown);
    },
    destroyed() {
      window.removeEventListener("keydown", this._onKeyDown);
    },
  },

  SplitPane: {
    mounted() {
      this._onKeyDown = (event) => {
        if (event.key === "ArrowLeft") {
          event.preventDefault();
          this.pushEvent("resize_split", { delta: -5 });
        } else if (event.key === "ArrowRight") {
          event.preventDefault();
          this.pushEvent("resize_split", { delta: 5 });
        }
      };
      this.el.addEventListener("keydown", this._onKeyDown);
    },
    destroyed() {
      this.el.removeEventListener("keydown", this._onKeyDown);
    },
  },

  VirtualList: {
    mounted() {
      const rowHeight = Number(this.el.dataset.rowHeight || 32);
      this._onScroll = () => {
        const offset = Math.floor(this.el.scrollTop / rowHeight);
        this.pushEvent("virtual_scroll", { offset });
      };
      this.el.addEventListener("scroll", this._onScroll, { passive: true });
    },
    destroyed() {
      this.el.removeEventListener("scroll", this._onScroll);
    },
  },

  CopyCode: {
    mounted() {
      this._onClick = async () => {
        const targetId = this.el.dataset.target;
        const target = targetId && document.getElementById(targetId);
        if (target && navigator.clipboard) {
          await navigator.clipboard.writeText(target.innerText);
        }
      };
      this.el.addEventListener("click", this._onClick);
    },
    destroyed() {
      this.el.removeEventListener("click", this._onClick);
    },
  },

  // D6 documented JS hook: pan and zoom for Explorer SVG visualizations.
  PanZoom: {
    mounted() {
      this._scale = 1;
      this._tx = 0;
      this._ty = 0;
      this._dragging = false;
      this._startX = 0;
      this._startY = 0;

      const apply = () => {
        const svg = this.el.querySelector("svg");
        if (svg) {
          svg.style.transformOrigin = "0 0";
          svg.style.transform = `translate(${this._tx}px, ${this._ty}px) scale(${this._scale})`;
        }
      };

      this._onWheel = (e) => {
        e.preventDefault();
        const factor = e.deltaY < 0 ? 1.1 : 0.9;
        this._scale = Math.min(4, Math.max(0.25, this._scale * factor));
        apply();
      };
      this._onDown = (e) => {
        this._dragging = true;
        this._startX = e.clientX - this._tx;
        this._startY = e.clientY - this._ty;
      };
      this._onMove = (e) => {
        if (!this._dragging) return;
        this._tx = e.clientX - this._startX;
        this._ty = e.clientY - this._startY;
        apply();
      };
      this._onUp = () => {
        this._dragging = false;
      };

      this.el.addEventListener("wheel", this._onWheel, { passive: false });
      this.el.addEventListener("mousedown", this._onDown);
      window.addEventListener("mousemove", this._onMove);
      window.addEventListener("mouseup", this._onUp);
    },
    destroyed() {
      this.el.removeEventListener("wheel", this._onWheel);
      this.el.removeEventListener("mousedown", this._onDown);
      window.removeEventListener("mousemove", this._onMove);
      window.removeEventListener("mouseup", this._onUp);
    },
  },
};
